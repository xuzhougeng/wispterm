// Keep the platform-specific struct tm layout and CRT aliases in C.
#ifndef _DEFAULT_SOURCE
#define _DEFAULT_SOURCE 1
#endif
#include <time.h>

int wispterm_local_offset_seconds(void) {
    time_t now = time(NULL);
    struct tm local;
    if (now == (time_t)-1) return 0;
#ifdef _WIN32
    if (localtime_s(&local, &now) != 0) return 0;
    time_t utc = _mkgmtime(&local);
#else
    if (localtime_r(&now, &local) == NULL) return 0;
    time_t utc = timegm(&local);
#endif
    return utc == (time_t)-1 ? 0 : (int)difftime(utc, now);
}
