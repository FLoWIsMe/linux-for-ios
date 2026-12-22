#import "TernSystemBridge.h"
#import <ios_system/ios_system.h>
#import <pthread.h>
#import <signal.h>

void tern_set_thread_streams(FILE *input, FILE *output, FILE *error, const void *context) {
    thread_stdin = input;
    thread_stdout = output;
    thread_stderr = error;
    thread_context = (void *)context;
}

void tern_clear_thread_streams(void) {
    thread_stdin = NULL;
    thread_stdout = NULL;
    thread_stderr = NULL;
    thread_context = NULL;
}

const void *tern_thread_context(void) {
    return thread_context;
}

static void tern_ignore_interrupt(int signal) {}

void tern_reset_interrupt_handler(void) {
    signal(SIGINT, tern_ignore_interrupt);
}

const void *tern_interrupt_handler(void) {
    struct sigaction action;
    if (sigaction(SIGINT, NULL, &action) != 0) return NULL;
    if (action.sa_handler == SIG_DFL || action.sa_handler == SIG_IGN || action.sa_handler == tern_ignore_interrupt) {
        return NULL;
    }
    return (const void *)action.sa_handler;
}

void tern_interrupt_process(pid_t pid, int signal) {
    pthread_t thread = ios_getThreadId(pid);
    // ios_system stores NULL for a process that has ended and -1 for one that has not started yet.
    if (thread == NULL || thread == (pthread_t)(intptr_t)-1) return;
    if (signal != 0) pthread_kill(thread, signal);
    else pthread_cancel(thread);
}
