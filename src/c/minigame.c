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
    int width = tb_width();    
    int startposition = 10;
    struct tb_event ev;
    bool gameruns = true;
    while (gameruns == true){
        tb_clear();
        tb_present();
        tb_peek_event(&ev, 50);
        if (ev.key == 'q') {
            gameruns = false; 
            }
    }





    tb_shutdown();
    return 0;
}