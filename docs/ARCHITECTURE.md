# Tern architecture

Tern is a native iOS terminal. It does not emulate a Linux kernel or an x86 CPU. Instead it runs a
real POSIX style shell written in Swift and a toolchain of Unix programs compiled for iOS as
dynamic frameworks (the ios_system ecosystem). This is the same approach a-Shell uses and it is
what makes the app fast, offline capable and acceptable to App Review.

```
+-------------------------------------------------------------------+
|  Tern.app (SwiftUI + UIKit)                                        |
|                                                                   |
|  TerminalScreen  TabBar  KeyboardBar  Onboarding  Settings  Hosts  |
|        |                                                          |
|  TerminalView (SwiftTerm)  <---- bytes ----  ShellSession         |
|        |  keystrokes ------------------------>   |  (TernCore)    |
|        |                                         |                |
|  IOSSystemExecutor  <--- ExternalCommand ---  Shell (interpreter) |
|        |                                                          |
|  ios_system.framework  --dlopen-->  files, text, shell, tar, awk, |
|                                     curl, ssh, vim, lg2, dash...  |
+-------------------------------------------------------------------+
```

## Packages

| Path | What it is |
| --- | --- |
| `Packages/TernCore` | Pure Swift, Foundation only. Shell interpreter, line editor, completion, history, highlighting, prompt, and `ShellSession` which ties them together. Builds and tests on macOS and Linux. |
| `Toolchain/frameworks/ios_system.xcframework` | Downloaded by the fetch script and linked by Xcode directly. |
| `Toolchain/manifest.tsv` | Every other prebuilt command framework with its download URL and SHA-256. |
| `scripts/fetch-toolchain.sh` | Downloads and verifies the frameworks into `Toolchain/frameworks` (git ignored). |
| `scripts/embed-toolchain.py` | Xcode build phase: copies the right slice of each framework into `Tern.app/Frameworks` and signs it. |
| `Tern/` | The iOS app. |
| `Support/TernSupport` | A tiny C framework the app links, so it loads before any toolchain framework. It carries launch-time shims the tools need from the OS (see below). |
| `project.yml` | XcodeGen spec that produces `Tern.xcodeproj`. |

## TernCore

### Shell (`Sources/TernCore/Shell`)

`Shell` parses and runs programs. It owns variables, functions, aliases, options and the working
directory of a session. The language is the POSIX shell plus the bash features people actually
use (`[[ ]]`, `$(( ))`, brace expansion, `local`, `function`, herestrings). See `docs/SHELL.md`.

External commands are delegated to a `CommandExecutor`:

* `IOSSystemExecutor` (in the app) runs commands with ios_system.
* `ProcessCommandExecutor` (macOS and Linux) spawns real processes. Tests use it, so the
  interpreter is exercised against real coreutils on every CI run.

The interpreter never calls `fork` or `exec` and never changes the process working directory
for its own needs: every path is resolved against the session's working directory, and the
directory is passed to the executor with each command. ios_system keeps a per session directory
and performs the process level `chdir` right before running a command.

Pipelines are built with POSIX pipes. Each stage runs on its own thread. Stages that are
builtins or compound commands run in a copied interpreter state (subshell semantics), external
stages go to the executor. Redirections are resolved to descriptors before a command runs and
handed over in `ExternalCommand` or `ShellIO`; no descriptor of the process is ever `dup2`ed.

### Line editor (`Sources/TernCore/LineEditor`)

A readline/fish class editor that works on bytes: it parses key sequences, keeps the buffer,
cursor, kill ring, undo stack and history position, and renders the prompt plus the line as a
sequence of terminal escape codes. It supports emacs key bindings, incremental reverse search,
tab completion with a candidate listing, fish style autosuggestions from history, and syntax
highlighting. The renderer handles wrapping across rows, wide characters and prompts that
contain escape sequences.

### Session (`Sources/TernCore/Session`)

`ShellSession` owns:

* the shell thread (runs `Shell.run`, blocks while commands execute),
* one output pipe shared by the shell, builtins, commands and the line editor; a drain thread
  forwards bytes in order to the `TerminalOutputSink` (the app feeds them to SwiftTerm),
* the keyboard router. In `prompt` mode bytes go to the line editor. While an external command
  runs, `CommandExecutor.inputRouting()` decides: `cooked` (local line editing, the finished line
  goes to the command's stdin pipe), `raw` (every byte goes to stdin, used by vim and ssh
  sessions), `rawToDescriptor` (every byte goes to ios_system's tty pipe, which less and more read
  keys from) or `question` (the same pipe, while a command asks something on the terminal itself:
  ssh's yes or no, a password). The last two win over a command's own raw mode, because ssh turns
  that on as it starts and asks its questions afterwards. `QuestionInput` reduces the keys to what
  an answer is made of, since ssh reads it byte by byte and takes an arrow key for text.

In raw mode and at a question Ctrl-C is a key, and what it does is up to the command. A command that
is not reading the keyboard (ssh while it connects, scp) would never see it, so a Ctrl-C that is
still unread after 0.3 seconds becomes an interrupt, unless the command has read keys before. Leaving
a question with Ctrl-C also ends the rest of the line or script that asked it.

Interactive commands are detected by ios_system itself, which calls back into the app through
`startInteractive` / `stopInteractive` (C symbols exported from the app with `@_cdecl`). The app
forwards them to `ShellSession.setRawInput`.

## The iOS app

* `IOSSystemExecutor` wraps ios_system: switches to the session (`ios_switchSession`), sets the
  thread streams (`thread_stdin`, `thread_stdout`, `thread_stderr` through a small C shim because
  Swift cannot assign C thread local variables), passes the window size, and quotes arguments the
  way ios_system's own `concatenateArgv` does so no second round of expansion happens.
* ios_system answers `isatty` by comparing a command's stream with the session's stream, so the
  executor keeps three long lived handles on the terminal as the session streams and shares them
  only with commands whose stdout, stderr or stdin really is the terminal; pipes and files get
  private handles. The session stdin is one fixed descriptor number that the keyboard pipe of the
  command reading the terminal is `dup2`ed onto. One tty pipe per session carries keystrokes to
  password prompts and pagers. The whole arrangement exists because pipeline stages start at the
  same time and ios_system keeps that state per session, not per command.
* Commands are threads that share the app's signal handlers, and Ctrl-C has to respect that. A
  command that installed a SIGINT handler gets the signal on its own thread; every other one, and any
  that is still there for a second Ctrl-C, is cancelled with `pthread_cancel`. `ios_kill` calls the
  handler on the thread that asks instead, and scp's handler ends in `exit`, which took the whole app
  down when that was the main thread.
* On resize the executor updates `LINES` and `COLUMNS` both in the process environment and in the
  running command's own copy (`ios_setenv`), then lets `ios_setWindowSize` send `SIGWINCH`; the
  iOS ports read the variables instead of `TIOCGWINSZ`.
* `TerminalScreen` hosts a SwiftTerm `TerminalView` per session and the custom keyboard bar.
  The view is `TernTerminalView`, a small subclass. The software keyboard only deletes when the
  `UITextInput` document behind the view has text before the caret, and SwiftTerm's document is a
  shadow of what the keyboard itself typed, empty after a completion, a history recall or a paste.
  The subclass mirrors the line being edited into that document (`ShellSession.editorLine`,
  reported through `didChangeLine`) without sending anything to the shell, and fills it with words
  while a command owns the screen. So every press reaches the command, and a long press speeds up
  from characters to words by itself, since the keyboard looks for the words in the document. Where
  the keyboard only repeats the key, `DeleteKeyAccelerator` from TernCore times the repeats and
  deletes the words (`ShellSession.deleteWordBackward` at the prompt, backspaces in a command).
* Everything the user sees is themed through `Theme`: a light and a dark variant for the chrome
  plus a set of 16 ANSI colors, background, foreground and cursor color for the terminal.
* Home is the Documents folder. `$HOME`, `~`, the Files app and the prompt's `~` all mean the
  same directory, and dotfiles (`.ternrc`, `.vimrc`, `.ssh`, `.gitconfig`) live in it where the
  user can see them. The a-Shell ecosystem assumes the opposite (HOME at the sandbox root,
  files in `$HOME/Documents`), and the prebuilt vim, lg2 and OpenSSH binaries bake
  `Documents/` into their default paths. `scripts/embed-toolchain.py` rewrites those string
  constants in place when it copies the frameworks (shorter strings, NUL padded, only in the
  `__TEXT` string sections), and `scripts/build-ssh.sh` / `scripts/build-vim.sh` make the same
  change at source level for frameworks built locally.
* `mount <name>` (`MountStore`, `FolderPicker`) attaches a folder from outside the sandbox. iOS
  only hands such folders out through the document picker, as a security-scoped URL whose
  sandbox extension is consumed with `startAccessingSecurityScopedResource`; that opens the real
  path for the whole process, so ls, vim, lg2 and every other in-process tool can use it. The
  store keeps a bookmark of the URL (implicitly security scoped on iOS) in
  `Library/Application Support/mounts.json`, resolves and reopens every bookmark during
  bootstrap, and links the real path at `~/mnt/<name>`. The link is what makes the folder look
  like a directory to the shell: `cd` keeps the logical path, every command `chdir`s to it, and
  `umount` only removes the link and the bookmark. `~/mnt` is created on the first mount and
  removed after the last, so the Files app never shows an empty folder.
* `claude` (`ClaudeAgent`, `AnthropicClient`, `ClaudeCredentials`) is a small coding agent. The API
  key lives in the Keychain (`claude login`), or the `ANTHROPIC_API_KEY` environment variable. The
  client streams the Messages API (server-sent events) and assembles the assistant's text and
  `tool_use` blocks; the agent runs the requested tools (run_command, read_file, write_file,
  list_directory) and feeds `tool_result` blocks back until the model stops. Commands run in an
  isolated sub-shell (`Shell.capture`) with its own ios_system session, seeded from the tab's
  current directory, so the agent never reenters the interactive interpreter it was launched from.
  The user confirms each command and file write unless `claude -y` is used. Model and endpoint are
  configurable (`claude model`, `ANTHROPIC_MODEL`, `ANTHROPIC_BASE_URL`).
* * `TernSupport` uses dyld interposing to answer `getpwuid`/`getpwnam` with a synthesized
  `mobile` user whenever the system user database cannot resolve the process user. ssh, scp,
  sftp, ssh-keygen and whoami all start with that lookup and refuse to run without it; devices
  have `/etc/passwd`, the Simulator does not. The shim tries the system first and only fills in
  for the current uid, so a real entry always wins.

## Threading summary

| Thread | Work |
| --- | --- |
| main | UI, SwiftTerm rendering, keyboard routing, line editor |
| shell thread (per session) | interpreter, blocking waits for input lines, blocking external commands |
| pipeline workers | one per concurrent pipeline stage |
| drain thread (per session) | reads the session output pipe, forwards to the terminal |
| ios_system command threads | created by ios_system for each command |

## Why not emulate Linux?

iOS forbids `fork`/`exec`, JIT compilation and loading unsigned code. An x86 interpreter (iSH's
approach) is a multi year engineering effort, runs slowly, and has been pulled from the App Store
before. Running native binaries compiled for iOS is fast and reliable. The trade off is that only
the bundled commands exist: there is no `apt`. The roadmap keeps a Linux emulation mode as a
possible later addition for people who need arbitrary binaries.
