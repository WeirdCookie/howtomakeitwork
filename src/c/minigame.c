#define _DEFAULT_SOURCE
#define _XOPEN_SOURCE
#define TB_IMPL

#include "termbox2.h"

#include <stdint.h>
#include <stdbool.h>
#include <stdlib.h>
#include <stdio.h>
#include <time.h>
#include <string.h>


int main(void) {
    tb_init();
    tb_shutdown();
    return 0;
}