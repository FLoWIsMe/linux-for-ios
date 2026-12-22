#ifndef TernSystemBridge_h
#define TernSystemBridge_h

#include <stdio.h>
#include <stdbool.h>
#include <sys/types.h>

/// Small C shim over the parts of ios_system that Swift cannot reach directly.
///
/// ios_system keeps the standard streams of the current command in C thread local
/// variables (`thread_stdin`, `thread_stdout`, `thread_stderr`, `thread_context`). Swift
/// cannot assign thread local C variables, so the executor sets them through these helpers
/// right before calling `ios_system` on a worker thread.

/// Sets the thread local streams and context used by the next `ios_system` call on this thread.
void tern_set_thread_streams(FILE *input, FILE *output, FILE *error, const void *context);

/// Clears the thread local streams (restores ios_system's session level defaults).
void tern_clear_thread_streams(void);

/// Returns the thread local context pointer of the calling thread (NULL if unset).
const void *tern_thread_context(void);

/// Ends the question a command is asking on the current session's tty (what `ios_activePager`
/// reports). Exported by ios_system but missing from its public header.
extern void ios_closetty(void);

/// Removes the SIGINT handler the last command left behind. Commands share the process and so its
/// signal handlers, and few take theirs with them. Afterwards the signal does nothing, which is not
/// its default action: that would end the process, which here is the app. For the same reason the
/// handlers of other signals stay. scp dies with an alarm still set, and it goes off later.
void tern_reset_interrupt_handler(void);

/// The SIGINT handler a command has installed, or NULL.
const void *tern_interrupt_handler(void);

/// Sends `signal` to the thread that runs the ios_system process `pid`, or, if `signal` is 0, cancels
/// it, which ends it at its next blocking call. Does nothing when the process has ended.
void tern_interrupt_process(pid_t pid, int signal);

#endif /* TernSystemBridge_h */
