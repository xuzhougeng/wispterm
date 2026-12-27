import { WebSocketServer } from "ws";

/**
 * The longest message the relay takes in; the connection that sends more is
 * closed. The same as on Cloudflare. `ws` itself would allow 100 MiB.
 */
export const MAX_MESSAGE_BYTES = 32 * 1024 * 1024;

export function createRelayWebSocketServer(): WebSocketServer {
  return new WebSocketServer({
    noServer: true,
    skipUTF8Validation: true,
    maxPayload: MAX_MESSAGE_BYTES,
  });
}
