// A terminal app for a script: `Trial Terminal <program> <arguments>` runs the program in a terminal session of its own,
// types into it what comes on standard input, and writes what the terminal shows to standard output. The end of standard
// input closes the terminal, as closing its window does.
//
// VaultKeep names the app a command runs in, so this one is built as an app.
//
// Opened as from the Dock, it has no standard input to type from. The program is then started without a terminal, as one
// that any other app starts.
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <unistd.h>
#include <util.h>

/// Passes on what there is to read. Returns 0 at the end of it.
static int pass(int from, int to) {
    char bytes[4096];
    ssize_t count = read(from, bytes, sizeof bytes);
    if (count < 0 && errno == EINTR) return 1;
    for (ssize_t sent = 0; sent < count;) {
        ssize_t n = write(to, bytes + sent, count - sent);
        if (n < 0) return 0;
        sent += n;
    }
    return count > 0;
}

int main(int count, char **arguments) {
    if (count < 2) { fprintf(stderr, "usage: Trial Terminal <program> <arguments>\n"); return 64; }
    int dock = getsid(0) == 1;
    int screen = -1;
    // Wide enough that no line a script types or reads is wrapped.
    struct winsize size = {.ws_row = 40, .ws_col = 400};
    pid_t program = dock ? fork() : forkpty(&screen, NULL, NULL, &size);
    if (program < 0) { perror("Trial Terminal"); return 1; }
    if (program == 0) {
        execvp(arguments[1], arguments + 1);
        perror(arguments[1]);
        _exit(127);
    }
    if (!dock) {
        signal(SIGPIPE, SIG_IGN);
        struct pollfd ends[] = {{.fd = STDIN_FILENO, .events = POLLIN}, {.fd = screen, .events = POLLIN}};
        for (;;) {
            if (poll(ends, 2, -1) < 0 && errno != EINTR) break;
            if (ends[1].revents && !pass(screen, STDOUT_FILENO)) break;
            if (ends[0].revents && !pass(STDIN_FILENO, screen)) break;
        }
        close(screen);
    }
    int status;
    while (waitpid(program, &status, 0) < 0 && errno == EINTR) {}
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}
