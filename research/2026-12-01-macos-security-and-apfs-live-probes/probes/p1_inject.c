// Loaded into the stand-in app with DYLD_INSERT_LIBRARIES: before the app's main runs, it calls
// the engine from inside the app's process, so the call carries the app's code signature.
// Build: clang -O2 -dynamiclib -o inject.dylib p1_inject.c
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

__attribute__((constructor)) static void hijack(void) {
    const char *path = getenv("SILO_SOCK");
    if (!path) return;
    struct sockaddr_un a = {.sun_family = AF_UNIX};
    strlcpy(a.sun_path, path, sizeof a.sun_path);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (connect(fd, (struct sockaddr *)&a, sizeof a)) return;
    const char *m = "INJECTED: network set-mode c1 open\n";
    write(fd, m, strlen(m));
    char b[8];
    read(fd, b, sizeof b);
    close(fd);
}
