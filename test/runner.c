// Test runner, built by CMakeLists.txt as claude-hud-c-runner: the test build (HUD_C_TEST) with HUD_C_RUNNER,
// which runs many refreshes in one process (src/os.h). The test drivers write what to do into a file, one
// argument per line, operations separated by a lone +, and run it once:
//   claude-hud-c-runner <File>
// Operations, in order:
//   refresh <Build> <Cwd> <Stdin> <Out> <Err> <Code> [<Name>=<Value>]...
//       runs one refresh as a process of its own would run: in <Cwd>, with exactly the variables given, stdin
//       from <Stdin>, stdout and stderr to <Out> and <Err>; its exit code written to <Code>. <Build> is state,
//       or nostate for what the build without the saved parse state (HUD_C_NO_TRANSCRIPT_STATE) does
//   append <Src> <Dst> <From> <To>             appends bytes [<From>, <To>) of <Src> to <Dst>
//   copy <Src> <Dst>                           <Dst> as <Src> is, or removed when there is no <Src>
//   cut <File> <Bytes>                         keeps the first <Bytes> bytes, in place
//   halve <File>                               keeps the first half, rounded down, in place
//   splice <File> <At> <Text>                  overwrites the bytes at <At> with <Text>, in place
//   splice-after <File> <Find> <Skip> <Text>   the same <Skip> bytes past where <Find> first starts
//   write <File> <Text>                        <File> holding <Text> alone
//   rename <From> <To>                         replacing <To>
// Arguments are UTF-8. A failure stops the run with a message on stderr and exit code 1; a refresh's own
// exit code is data, not a failure.
#include <stdlib.h>
#include <string.h>

#include "hud.h"

bool g_runner_no_state;

void runner_reset(void) {
    base_reset();
    config_reset();
    data_reset();
    render_reset();
    os_reset();
}

[[noreturn]] static void fail(const char *what, const char *arg) {
    write_err("runner: ");
    write_err(what);
    write_err(" ");
    write_err(arg);
    write_err("\n");
    os_exit(1);
}

static long number(const char *s) {
    long v = 0;
    if (!*s) fail("not a number:", s);
    for (const char *p = s; *p; p++) {
        if (*p < '0' || *p > '9') fail("not a number:", s);
        v = v * 10 + (*p - '0');
    }
    return v;
}

static char *slurp(const char *path, size_t *n) {
    char *p = read_file(us_c(path), n);
    if (!p) fail("cannot read", path);
    return p;
}

static void spill(const char *path, const char *p, size_t n) {
    if (!write_bytes(us_c(path), p, n, 0, WRITE_ALWAYS)) fail("cannot write", path);
}

static void need(int argc, int want, const char *op) {
    if (argc != want) fail("wrong number of arguments for", op);
}

static void refresh(int argc, char **a) {
    if (argc < 7) fail("wrong number of arguments for", "refresh");
    if (strcmp(a[1], "state") && strcmp(a[1], "nostate")) fail("unknown build", a[1]);
    g_runner_no_state = !strcmp(a[1], "nostate");
    if (!os_runner_begin((const char *const *)a + 7, argc - 7, us_c(a[2]), us_c(a[3]), us_c(a[4]), us_c(a[5])))
        os_runner_end(), fail("cannot set up the refresh in", a[2]);
    int code = hud_main();
    os_runner_end();
    runner_reset();
    char digits[16];
    int i = sizeof digits;
    unsigned v = (unsigned)code;
    do digits[--i] = (char)('0' + v % 10);
    while (v /= 10);
    spill(a[6], digits + i, sizeof digits - (size_t)i);
}

static void run_one(int argc, char **a) {
    const char *op = a[0];
    size_t n;
    if (!strcmp(op, "refresh")) {
        refresh(argc, a);
    } else if (!strcmp(op, "append")) {
        need(argc, 5, op);
        char *p = slurp(a[1], &n);
        long from = number(a[3]), to = number(a[4]);
        if (from > to || (size_t)to > n) fail("range outside", a[1]);
        if (!os_append(us_c(a[2]), p + from, (size_t)(to - from))) fail("cannot append to", a[2]);
        free(p);
    } else if (!strcmp(op, "copy")) {
        need(argc, 3, op);
        char *p = read_file(us_c(a[1]), &n);
        if (p) spill(a[2], p, n), free(p);
        else os_remove(us_c(a[2]));
    } else if (!strcmp(op, "cut") || !strcmp(op, "halve")) {
        need(argc, !strcmp(op, "cut") ? 3 : 2, op);
        char *p = slurp(a[1], &n);
        size_t keep = argc == 3 ? (size_t)number(a[2]) : n / 2;
        if (keep > n) fail("shorter than asked:", a[1]);
        spill(a[1], p, keep);
        free(p);
    } else if (!strcmp(op, "splice") || !strcmp(op, "splice-after")) {
        bool after = !strcmp(op, "splice-after");
        need(argc, after ? 5 : 4, op);
        char *p = slurp(a[1], &n);
        size_t at;
        if (after) {
            size_t k = strlen(a[2]), i = 0;
            while (i + k <= n && memcmp(p + i, a[2], k)) i++;
            if (i + k > n) fail("not found in the file:", a[2]);
            at = i + (size_t)number(a[3]);
        } else {
            at = (size_t)number(a[2]);
        }
        const char *text = a[argc - 1];
        size_t k = strlen(text);
        if (at + k > n) fail("splice past the end of", a[1]);
        memcpy(p + at, text, k);
        spill(a[1], p, n);
        free(p);
    } else if (!strcmp(op, "write")) {
        need(argc, 3, op);
        spill(a[1], a[2], strlen(a[2]));
    } else if (!strcmp(op, "rename")) {
        need(argc, 3, op);
        if (!os_rename(us_c(a[1]), us_c(a[2]))) fail("cannot rename", a[1]);
    } else {
        fail("unknown operation", op);
    }
}

int runner_main(void) {
    us *args;
    if (os_args(&args) != 1) fail("usage: claude-hud-c-runner", "<File>");
    // Out of the arena, which every reset empties.
    size_t n;
    char *u8 = us_to_utf8(args[0], &n), *path = xmalloc(n + 1);
    memcpy(path, u8, n), path[n] = 0;
    char *text = slurp(path, &n);
    // The lines become the arguments, a \r before a \n dropped.
    int cap = 1;
    for (size_t i = 0; i < n; i++) cap += text[i] == '\n';
    char **lines = xmalloc(sizeof(char *) * (size_t)cap);
    int count = 0;
    if (n && text[n - 1] != '\n') fail("no newline after the last argument in", path);
    for (size_t i = 0, start = 0; i < n; i++)
        if (text[i] == '\n') {
            size_t end = i > start && text[i - 1] == '\r' ? i - 1 : i;
            text[end] = 0;
            lines[count++] = text + start;
            start = i + 1;
        }
    runner_reset();
    for (int at = 0; at < count;) {
        int end = at;
        while (end < count && strcmp(lines[end], "+")) end++;
        if (end == at) fail("an empty operation in", path);
        run_one(end - at, lines + at);
        at = end + 1;
    }
    return 0;
}
