// flood DIR PROCS SECONDS: PROCS processes each create a file in DIR, write one byte to it,
// close and remove it, as fast as they can for SECONDS. Prints the operations done (each one is
// three reports: create, write, unlink) and their rate.
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static double now(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec + t.tv_nsec / 1e9;
}

int main(int argc, char **argv)
{
	const char *dir = argv[1];
	int procs = atoi(argv[2]);
	double secs = atof(argv[3]), t0 = now();
	long *counts = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
	long total = 0;

	for (int p = 0; p < procs; p++) {
		if (fork() == 0) {
			char name[256];
			long i = 0;
			for (;;) {
				snprintf(name, sizeof(name), "%s/f%d-%ld", dir, p, i);
				int fd = open(name, O_CREAT | O_WRONLY | O_TRUNC, 0644);
				if (fd < 0 || write(fd, "x", 1) != 1)
					_exit(1);
				close(fd);
				unlink(name);
				if ((++i & 255) == 0 && now() - t0 > secs)
					break;
			}
			counts[p] = i;
			_exit(0);
		}
	}
	for (int p = 0; p < procs; p++)
		wait(NULL);
	for (int p = 0; p < procs; p++)
		total += counts[p];
	printf("ops %ld seconds %.3f per_s %.0f\n", total, now() - t0, total / (now() - t0));
	return 0;
}
