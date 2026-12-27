#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// A live WebSocket connection. Obj-C objects are retained into this C struct
// (the bridge is compiled without ARC, matching the other *_macos_bridge.m
// files), so they survive across the connect/send/receive/close C calls.
typedef struct WispWsConn {
    NSURLSession *session;
    NSURLSessionWebSocketTask *task;
    // Remainder of an oversized message awaiting delivery: NSURLSession hands us
    // whole messages, but the caller's buffer is io_chunk_size, so a larger
    // message is sliced into utf8_fragment chunks across successive receives.
    NSMutableData *pending;
    bool pending_is_text;
    // Wakes the receive call: signalled once by every receive that completes
    // and once by shutdown. See wispterm_macos_ws_receive.
    dispatch_semaphore_t wake;
    atomic_bool shut;
} WispWsConn;

// Dispatch objects are only reference-counted for us by the compiler under
// ARC (OS_OBJECT_USE_OBJC_RETAIN_RELEASE). These bridges build without ARC, so
// OS_OBJECT_USE_OBJC is 1 (dispatch objects are ObjC objects) while nothing
// balances the +1 from dispatch_semaphore_create: gating on OS_OBJECT_USE_OBJC
// compiled this release out and leaked one semaphore per WebSocket call
// (mirrors http_client_macos_bridge.m).
static void wispterm_ws_release_semaphore(dispatch_semaphore_t sema) {
#if !OS_OBJECT_USE_OBJC_RETAIN_RELEASE
    dispatch_release(sema);
#else
    (void)sema;
#endif
}

static void wispterm_ws_retain_semaphore(dispatch_semaphore_t sema) {
#if !OS_OBJECT_USE_OBJC_RETAIN_RELEASE
    dispatch_retain(sema);
#else
    (void)sema;
#endif
}

// The outcome of one receive, shared by the call that waits for it and the
// completion handler that reports it. Whichever is done with it last frees
// it: after a shutdown the call returns at once, and a handler that only
// fires later, or never, must find nothing gone.
@interface WispWsReceive : NSObject {
  @public
    dispatch_semaphore_t wake;
    NSData *payload;
    BOOL is_text;
    BOOL failed;
    BOOL done;
}
@end

@implementation WispWsReceive

- (void)dealloc {
    [payload release];
    if (wake != NULL) wispterm_ws_release_semaphore(wake);
    [super dealloc];
}

@end

// Copy the head of conn->pending into the caller buffer, fragmenting text
// messages that exceed it. out_type: 0=utf8_message (final), 1=utf8_fragment,
// 3=other (binary; the consumer ignores these, so deliver one chunk and drop).
static long wispterm_ws_emit_pending(WispWsConn *conn, char *buffer, size_t buffer_len, int32_t *out_type) {
    NSUInteger total = conn->pending.length;
    NSUInteger take = (total < buffer_len) ? total : buffer_len;
    if (take > 0) memcpy(buffer, conn->pending.bytes, take);

    BOOL is_final = (take == total);
    if (conn->pending_is_text) {
        *out_type = is_final ? 0 : 1;
    } else {
        *out_type = 3;
    }

    if (is_final || !conn->pending_is_text) {
        [conn->pending setLength:0];
    } else {
        [conn->pending replaceBytesInRange:NSMakeRange(0, take) withBytes:NULL length:0];
    }
    return (long)take;
}

// Reports how the opening handshake of one WebSocket task ended. The session
// retains its delegate until it is invalidated, so a callback that arrives
// after the connect call has given up still finds the semaphore alive.
//
// The handshake used to be confirmed with a ping. That does not work for a
// server that speaks first: NSURLSessionWebSocketTask delivers frames in
// order, so a pong queued behind a message nobody has received yet is never
// reported, and the relay greets a controller with a `peer-status` message
// the moment it connects.
@interface WispWsOpenWaiter : NSObject <NSURLSessionWebSocketDelegate> {
  @public
    dispatch_semaphore_t sema;
    BOOL finished;
    BOOL opened;
    int32_t http_status;
}
@end

@implementation WispWsOpenWaiter

- (instancetype)init {
    self = [super init];
    if (self != nil) sema = dispatch_semaphore_create(0);
    return self;
}

- (void)dealloc {
    wispterm_ws_release_semaphore(sema);
    [super dealloc];
}

- (void)URLSession:(NSURLSession *)session
          webSocketTask:(NSURLSessionWebSocketTask *)webSocketTask
    didOpenWithProtocol:(NSString *)protocol {
    @synchronized(self) {
        if (finished) return;
        finished = YES;
        opened = YES;
        http_status = 101;
    }
    dispatch_semaphore_signal(sema);
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    @synchronized(self) {
        // After the socket opened this is an ordinary disconnect, which the
        // receive call reports.
        if (finished) return;
        finished = YES;
        NSURLResponse *response = task.response;
        if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
            http_status = (int32_t)((NSHTTPURLResponse *)response).statusCode;
        }
    }
    dispatch_semaphore_signal(sema);
}

@end

// out_http_status (optional) receives the HTTP status the server answered the
// upgrade request with: 101 on success, the refusal's status (404, 429, a
// page's 200, ...) when it would not open a WebSocket, 0 when there was no
// HTTP answer at all (unreachable host, TLS failure, timeout).
//
// authorization is the value of the Authorization header; empty sends none.
void *wispterm_macos_ws_connect(bool secure, const char *host, uint16_t port, const char *object_name, const char *authorization, double timeout_seconds, int32_t *out_http_status) {
    @autoreleasepool {
        if (out_http_status != NULL) *out_http_status = 0;
        if (host == NULL || object_name == NULL) return NULL;
        NSString *host_str = [NSString stringWithUTF8String:host];
        NSString *object_str = [NSString stringWithUTF8String:object_name];
        NSString *authorization_str = authorization != NULL ? [NSString stringWithUTF8String:authorization] : @"";
        if (host_str == nil || object_str == nil || authorization_str == nil) return NULL;

        NSString *scheme = secure ? @"wss" : @"ws";
        NSString *url_str = [NSString stringWithFormat:@"%@://%@:%u%@", scheme, host_str, (unsigned)port, object_str];
        NSURL *url = [NSURL URLWithString:url_str];
        if (url == nil) return NULL;
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
        if (authorization_str.length > 0) [request setValue:authorization_str forHTTPHeaderField:@"Authorization"];

        NSTimeInterval timeout = timeout_seconds > 0 ? (NSTimeInterval)timeout_seconds : 10.0;
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        config.timeoutIntervalForRequest = timeout;
        // No timeoutIntervalForResource: that one bounds the whole life of the
        // task, not the handshake. Ten seconds after connecting it left the
        // socket working but past cancelling: cancel no longer completed the
        // receive in flight, and whoever then waited for the receive thread
        // waited for ever. The handshake is bounded by the wait below.
        WispWsOpenWaiter *waiter = [[[WispWsOpenWaiter alloc] init] autorelease];
        if (waiter == nil) return NULL;
        NSURLSession *session = [NSURLSession sessionWithConfiguration:config delegate:waiter delegateQueue:nil];
        NSURLSessionWebSocketTask *task = [session webSocketTaskWithRequest:request];
        if (task == nil) {
            [session invalidateAndCancel];
            return NULL;
        }
        [task resume];

        // Wait for the handshake before reporting success, so a dead endpoint
        // surfaces as a connect error (like the Windows upgrade handshake)
        // rather than a silently-broken socket.
        int64_t wait_ns = (int64_t)((timeout + 5.0) * NSEC_PER_SEC);
        long wait_result = dispatch_semaphore_wait(waiter->sema, dispatch_time(DISPATCH_TIME_NOW, wait_ns));

        BOOL opened = NO;
        @synchronized(waiter) {
            opened = waiter->opened;
            if (out_http_status != NULL) *out_http_status = waiter->http_status;
        }

        if (wait_result != 0 || !opened) {
            [task cancel];
            [session invalidateAndCancel];
            return NULL;
        }

        WispWsConn *conn = calloc(1, sizeof(WispWsConn));
        if (conn == NULL) {
            [task cancel];
            [session invalidateAndCancel];
            return NULL;
        }
        conn->session = [session retain];
        conn->task = [task retain];
        conn->pending = [[NSMutableData alloc] init];
        conn->pending_is_text = false;
        conn->wake = dispatch_semaphore_create(0);
        atomic_init(&conn->shut, false);
        return conn;
    }
}

bool wispterm_macos_ws_send(void *handle, const char *bytes, size_t len) {
    @autoreleasepool {
        WispWsConn *conn = (WispWsConn *)handle;
        if (conn == NULL || conn->task == nil) return false;

        NSData *data = [NSData dataWithBytes:(bytes != NULL ? bytes : "") length:len];
        NSString *text = [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease];
        NSURLSessionWebSocketMessage *msg = (text != nil)
            ? [[[NSURLSessionWebSocketMessage alloc] initWithString:text] autorelease]
            : [[[NSURLSessionWebSocketMessage alloc] initWithData:data] autorelease];

        dispatch_semaphore_t sema = dispatch_semaphore_create(0);
        __block BOOL ok = NO;
        [conn->task sendMessage:msg completionHandler:^(NSError *error) {
            ok = (error == nil);
            dispatch_semaphore_signal(sema);
        }];
        // Block until the send resolves (mirrors the synchronous Windows send);
        // the handler always fires, so the semaphore is safe to release after.
        dispatch_semaphore_wait(sema, DISPATCH_TIME_FOREVER);
        wispterm_ws_release_semaphore(sema);
        return ok;
    }
}

long wispterm_macos_ws_receive(void *handle, char *buffer, size_t buffer_len, int32_t *out_type) {
    @autoreleasepool {
        WispWsConn *conn = (WispWsConn *)handle;
        if (conn == NULL || buffer == NULL || buffer_len == 0 || out_type == NULL) return -1;

        // Drain a buffered remainder from a previous oversized message first.
        if (conn->pending.length > 0) {
            return wispterm_ws_emit_pending(conn, buffer, buffer_len, out_type);
        }

        if (atomic_load(&conn->shut)) return -1;

        WispWsReceive *result = [[[WispWsReceive alloc] init] autorelease];
        if (result == nil) return -1;
        result->wake = conn->wake;
        wispterm_ws_retain_semaphore(result->wake);
        [conn->task receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage *message, NSError *error) {
            @synchronized(result) {
                if (error != nil || message == nil) {
                    result->failed = YES;
                } else if (message.type == NSURLSessionWebSocketMessageTypeString) {
                    result->is_text = YES;
                    result->payload = [[message.string dataUsingEncoding:NSUTF8StringEncoding] retain];
                } else {
                    result->is_text = NO;
                    result->payload = [message.data retain];
                }
                result->done = YES;
            }
            dispatch_semaphore_signal(result->wake);
        }];

        // Block until a message arrives or the socket is torn down. Shutdown
        // wakes this call itself rather than relying on the cancelled task to
        // complete the receive, which NSURLSession does not always do.
        for (;;) {
            dispatch_semaphore_wait(conn->wake, DISPATCH_TIME_FOREVER);
            @synchronized(result) {
                if (result->done) break;
            }
            if (atomic_load(&conn->shut)) return -1;
        }

        @synchronized(result) {
            if (result->failed) return -1;
            if (result->payload == nil) {
                *out_type = 3;
                return 0;
            }
            conn->pending_is_text = result->is_text;
            [conn->pending setData:result->payload];
        }
        return wispterm_ws_emit_pending(conn, buffer, buffer_len, out_type);
    }
}

// Tear the socket down (idempotent). Unblocks an in-flight receive but does NOT
// free the connection — the receive thread may still be running; the caller
// frees via wispterm_macos_ws_free after joining it.
void wispterm_macos_ws_shutdown(void *handle) {
    @autoreleasepool {
        WispWsConn *conn = (WispWsConn *)handle;
        if (conn == NULL) return;
        if (!atomic_exchange(&conn->shut, true)) dispatch_semaphore_signal(conn->wake);
        if (conn->task != nil) {
            [conn->task cancelWithCloseCode:NSURLSessionWebSocketCloseCodeNormalClosure reason:nil];
        }
        if (conn->session != nil) {
            [conn->session invalidateAndCancel];
        }
    }
}

void wispterm_macos_ws_free(void *handle) {
    @autoreleasepool {
        WispWsConn *conn = (WispWsConn *)handle;
        if (conn == NULL) return;
        [conn->task release];
        [conn->session release];
        [conn->pending release];
        if (conn->wake != NULL) wispterm_ws_release_semaphore(conn->wake);
        conn->wake = NULL;
        conn->task = nil;
        conn->session = nil;
        conn->pending = nil;
        free(conn);
    }
}
