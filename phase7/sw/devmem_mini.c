/* Minimal mmap()-based /dev/mem peek/poke, for boards without devmem/devmem2.
 * Usage: devmem_mini <hex_addr> [hex_value]
 *   read:  devmem_mini 0xFF200004
 *   write: devmem_mini 0xFF200000 0x1
 */
#include <stdio.h>
#include <stdlib.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: %s <hex_addr> [hex_value]\n", argv[0]);
        return 1;
    }
    unsigned long addr = strtoul(argv[1], NULL, 0);

    int fd = open("/dev/mem", O_RDWR | O_SYNC);
    if (fd < 0) { perror("open /dev/mem"); return 1; }

    long pagesize = sysconf(_SC_PAGESIZE);
    unsigned long page_base = addr & ~(unsigned long)(pagesize - 1);
    unsigned long page_off  = addr - page_base;

    void *map = mmap(NULL, pagesize, PROT_READ | PROT_WRITE, MAP_SHARED, fd, page_base);
    if (map == MAP_FAILED) { perror("mmap"); close(fd); return 1; }

    volatile unsigned int *reg = (volatile unsigned int *)((char *)map + page_off);

    if (argc >= 3) {
        unsigned int val = strtoul(argv[2], NULL, 0);
        *reg = val;
        printf("wrote 0x%08x to 0x%08lx\n", val, addr);
    } else {
        unsigned int val = *reg;
        printf("0x%08lx = 0x%08x\n", addr, val);
    }

    munmap(map, pagesize);
    close(fd);
    return 0;
}
