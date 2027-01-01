// The die controllers have nothing to do in the network test.
int main(unsigned long hart) { (void)hart; for (;;) __asm__ volatile("wfi"); }
