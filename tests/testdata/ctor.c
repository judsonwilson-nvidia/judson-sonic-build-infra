/* A library with no callable API. Its entire observable effect is a constructor, which is
 * the shape --as-needed removes silently: the linker drops a library no symbol references,
 * so the constructor never runs, at rc=0 and with no diagnostic.
 *
 * Real instances of this shape are plugin/handler self-registration, sanitizer runtimes,
 * and anything whose initialisation happens before main().
 */
#include <stdio.h>

__attribute__((constructor)) static void announce(void) {
  puts("CTOR");
  fflush(stdout);
}
