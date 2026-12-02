// Stands in for Silo.app: connects to the engine's socket and sends one harmless call.
// Build: clang -O2 -o fakeapp p1_fakeapp.c
// Signed four ways for the injection runs (dyld.ent holds allow-dyld-environment-variables,
// dyldlv.ent that and disable-library-validation):
//   codesign -f -s - -i dev.silo.app fakeapp_plain
//   codesign -f -s - -i dev.silo.app --options runtime fakeapp_hard
//   codesign -f -s - -i dev.silo.app --options runtime --entitlements dyld.ent fakeapp_harddyld
//   codesign -f -s - -i dev.silo.app --options runtime --entitlements dyldlv.ent fakeapp_harddyldlv
// Run against `p1_peerid serve $SOCK 9 -r 'identifier "dev.silo.app"'`:
//   SILO_SOCK=$SOCK DYLD_INSERT_LIBRARIES=$PWD/inject.dylib ./fakeapp_plain
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

int main(int argc, char **argv) {
    const char *path = argc > 1 ? argv[1] : getenv("SILO_SOCK");
    struct sockaddr_un a = {.sun_family = AF_UNIX};
    strlcpy(a.sun_path, path, sizeof a.sun_path);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (connect(fd, (struct sockaddr *)&a, sizeof a)) { perror("connect"); return 1; }
    const char *m = "app: list computers\n";
    write(fd, m, strlen(m));
    char b[8] = {0};
    read(fd, b, sizeof b - 1);
    close(fd);
    return 0;
}
