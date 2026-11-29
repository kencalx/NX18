// Host helper threads' class (hle_thread.c dm_host_helper_qos): a thread pthread_create makes with no attributes runs at the default class, whatever its creator's, so each
// helper (the silent sink, the audio release notifier, the vsync event, the movie decoder) sets the class it names; DM_HELPER_QOS=0 leaves it the default one (DM_QOS_MAP off)
#include "../dm.h"
#include <assert.h>
#include <pthread/qos.h>
#include <spawn.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <unistd.h>
extern char **environ;
#include "../hle_thread.c"

static void *helper(void *p) { dm_host_helper_qos(QOS_CLASS_USER_INTERACTIVE); *(qos_class_t *)p = qos_class_self(); return NULL; }
static void *plain(void *p) { *(qos_class_t *)p = qos_class_self(); return NULL; }
// A child made with no attributes by a user-interactive thread (a guest thread's class)
static qos_class_t child_of_interactive(void *(*fn)(void *)) {
    qos_class_t got = QOS_CLASS_UNSPECIFIED; pthread_t t;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    assert(!pthread_create(&t, NULL, fn, &got)); pthread_join(t, NULL);
    return got;
}
int main(int argc, char **argv) {
    alarm(20);
    if (argc > 1) {   // a fresh process with DM_HELPER_QOS=0
        svc_thread_main_init();
        qos_class_t q = child_of_interactive(helper);
        printf("  DM_HELPER_QOS=0: a helper runs at %#x\n", q);
        return q == QOS_CLASS_DEFAULT ? 0 : 1;
    }
    unsetenv("DM_HELPER_QOS"); unsetenv("DM_QOS_MAP");
    svc_thread_main_init();
    qos_class_t p = child_of_interactive(plain), h = child_of_interactive(helper);
    printf("  a plain child of a user-interactive thread runs at %#x; a helper at %#x\n", p, h);
    assert(p == QOS_CLASS_DEFAULT);   // the platform's rule the helpers answer: if this changes, the class they set is no longer needed
    assert(h == QOS_CLASS_USER_INTERACTIVE);
    puts("PASS: a helper sets the class it names (a plain child would run at the default class)");
    setenv("DM_HELPER_QOS", "0", 1);   // read in a fresh process: svc_thread_main_init runs once
    char *args[] = {argv[0], "off", NULL}; pid_t pid; int st = 0;
    assert(!posix_spawn(&pid, argv[0], NULL, NULL, args, environ) && waitpid(pid, &st, 0) == pid);
    assert(WIFEXITED(st) && WEXITSTATUS(st) == 0);
    puts("PASS: DM_HELPER_QOS=0 leaves helpers the default class, as before");
    return 0;
}
