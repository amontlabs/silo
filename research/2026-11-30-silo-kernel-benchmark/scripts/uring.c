// uring PATH N: writes N blocks of 4 KiB to PATH through io_uring (IORING_OP_WRITE), never
// through write(2), then prints the process id, the inode and the time before and after on
// CLOCK_MONOTONIC.
#include <fcntl.h>
#include <liburing.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static long long mono(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec * 1000000000LL + t.tv_nsec;
}

int main(int argc, char **argv)
{
	struct io_uring ring;
	static char buf[4096];
	int n = atoi(argv[2]);
	int fd = open(argv[1], O_CREAT | O_WRONLY | O_TRUNC, 0644);
	struct stat st;
	long long t0 = mono();

	memset(buf, 'u', sizeof(buf));
	if (fd < 0 || io_uring_queue_init(8, &ring, 0) < 0)
		return 1;
	for (int i = 0; i < n; i++) {
		struct io_uring_sqe *sqe = io_uring_get_sqe(&ring);
		struct io_uring_cqe *cqe;

		io_uring_prep_write(sqe, fd, buf, sizeof(buf), (unsigned long long)i * sizeof(buf));
		io_uring_submit(&ring);
		if (io_uring_wait_cqe(&ring, &cqe) < 0 || cqe->res != sizeof(buf))
			return 2;
		io_uring_cqe_seen(&ring, cqe);
	}
	fstat(fd, &st);
	printf("{\"pid\": %d, \"ino\": %llu, \"dev\": %llu, \"size\": %lld, \"t0\": %lld, \"t1\": %lld}\n", getpid(),
	       (unsigned long long)st.st_ino, (unsigned long long)st.st_dev, (long long)st.st_size, t0, mono());
	return 0;
}
