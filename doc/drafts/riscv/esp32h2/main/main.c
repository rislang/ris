#include <stdio.h>
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

/* The ris program's tape, a static buffer (see ris/bare.ri). */
unsigned char ris_tape[4096] __attribute__((aligned(8)));

int ris_count_primes(int limit);
void ris_blink(int pin, int times);

void app_main(void)
{
    printf("ris: primes below 1000 = %d\n", ris_count_primes(1000));
    ris_blink(8, 3);
    printf("ris: blink done\n");
}
