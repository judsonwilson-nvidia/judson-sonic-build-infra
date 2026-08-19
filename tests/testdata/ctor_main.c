/* Links libctor.so and deliberately references nothing from it, so the only thing that
 * decides whether "CTOR" is printed is whether the link kept the library.
 */
#include <stdio.h>

int main(void) {
  puts("MAIN");
  return 0;
}
