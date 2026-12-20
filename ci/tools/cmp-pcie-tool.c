/*
 * cmp-pcie-tool: BAR0 steps of the PCIe speed-up for fuse-burned CMP 170HX 8 GB cards (10de:20c2), without Python.
 *
 *   cmp-pcie-tool fuses <0000:bb:00.0>   read only: prints the four PCIe option registers on one line
 *   cmp-pcie-tool e1 <0000:bb:00.0>      the Gen4 PHY init (E1): seven read-modify-writes, see below
 *
 * A C port of cmp170hx-8gb-vfi-tools tools/pcie/cmp-e1steps (MIT, commit d7a2332), step for step and check for check,
 * with the Unraid change of that plugin (the Xid count reads dmesg; Unraid has no journalctl). Also MIT.
 *
 * fuses: gen3_speed=<OPT_DISABLE_GEN3_SPEED 0x820250> boot_gen3=<OPT_PCIE_BOOT_GEN3_DIS 0x820580>
 *        boot_gen23=<OPT_PCIE_BOOT_GEN23_DIS 0x82057c> magic_d=<PCIE_MAGIC_BITS_D 0x820520>, 8 hex digits each.
 *        A stock card reads 1, 1, 1 and 16680000. Gen3 needs the first two at 0; Gen4 also needs boot_gen23 at 0 and
 *        magic_d bit 25 clear. Exit 0 printed; 1 usage, not a 20c2 card, or BAR0 not readable.
 *
 * e1: with the driver bound and the link at Gen3 at both ends. Seven read-modify-writes in BAR0, one at a time,
 *     non-link registers first and the link-rate registers last. After each write: readback, LnkSta and AER UESta at
 *     both ends, Xid count; it stops at the first unreadable link, speed or width change, or new Xid. It never
 *     retrains; cmp-gen4retrain does that afterwards. Refuses unless: device 0x20c2, PCIE_BOOT_GEN23_DISABLE
 *     (0x82057c) reads 0, DISABLE_SW_OVERRIDE (0x820084) bit 0 reads 1, no compute process on the card, Gen3 at both
 *     ends. A card whose GEN23 fuse is still set halted the host at write 7. Before write 7 (LINK_CONFIG_0) it sets
 *     Hardware Autonomous Speed Disable (LnkCtl2 bit 5) on root port and card, then keeps 3 s with no BAR0 access
 *     and reads the root port before the card.
 *     Exit 0 done; 1 refused (nothing written); 2 stopped before a write (register unreadable); 3 stopped after a
 *     write (link or Xid changed); 4 port not healthy after write 7.
 *
 * Every register access is one aligned 32-bit load or store through a volatile pointer. Output is unbuffered, so a
 * caller keeps every line even if the host goes down. CMP_SYSFS (default /sys) is only for tests; setpci, dmesg and
 * nvidia-smi are found on PATH.
 */
#define _GNU_SOURCE
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <limits.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define MAP_LEN 0x824000u

static char G[16], RP[16];                 /* card and root port, dddd:bb:dd.f */
static volatile uint32_t *bar;

static int valid_bdf(const char *s)
{
    static const char pat[] = "xxxx:xx:xx.x";
    if (strlen(s) != sizeof(pat) - 1) return 0;
    for (size_t i = 0; pat[i]; i++) {
        if (pat[i] == 'x' ? !(isdigit((unsigned char)s[i]) || (s[i] >= 'a' && s[i] <= 'f')) : s[i] != pat[i]) return 0;
    }
    return s[11] <= '7';
}

static void say(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void say(const char *fmt, ...)
{
    char ts[16]; time_t t = time(NULL); va_list ap;
    strftime(ts, sizeof ts, "%H:%M:%S", localtime(&t));
    printf("%s ", ts);
    va_start(ap, fmt); vprintf(fmt, ap); va_end(ap);
    putchar('\n');
}

static void msleep(long ms)
{
    struct timespec ts = { ms / 1000, (ms % 1000) * 1000000L };
    while (nanosleep(&ts, &ts) && errno == EINTR) {}
}

/* first line of a command's output, trailing whitespace stripped */
static void run1(const char *cmd, char *out, size_t n)
{
    FILE *p = popen(cmd, "r"); out[0] = 0;
    if (!p) return;
    if (!fgets(out, (int)n, p)) out[0] = 0;
    { char junk[256]; while (fgets(junk, sizeof junk, p)) {} }
    pclose(p);
    for (size_t l = strlen(out); l && isspace((unsigned char)out[l - 1]); l--) out[l - 1] = 0;
}

/* setpci read; "LOST" when empty or all ones (the card or port is not answering) */
static const char *sp(const char *dev, const char *reg, char *out, size_t n)
{
    char cmd[96];
    snprintf(cmd, sizeof cmd, "setpci -s %s %s 2>/dev/null", dev, reg);
    run1(cmd, out, n);
    for (char *c = out; *c; c++) *c = (char)tolower((unsigned char)*c);
    if (!out[0] || !strcmp(out, "ffff") || !strcmp(out, "ffffffff")) snprintf(out, n, "LOST");
    return out;
}

static void setpci_w(const char *dev, const char *arg)
{
    char cmd[96];
    snprintf(cmd, sizeof cmd, "setpci -s %s %s >/dev/null 2>&1", dev, arg);
    if (system(cmd)) {}
}

static long hexv(const char *s) { return strcmp(s, "LOST") ? strtol(s, NULL, 16) : -1; }

static long xid(void)
{
    FILE *p = popen("dmesg 2>/dev/null", "r"); char l[1024]; long n = 0;
    if (!p) return -1;
    while (fgets(l, sizeof l, p)) if (strstr(l, "NVRM: Xid")) n++;
    pclose(p);
    return n;
}

static char *link_s(char *o, size_t n)
{
    char a[16], b[16], c[16], d[16];
    snprintf(o, n, "card %s ue %s | port %s ue %s | xid %ld", sp(G, "CAP_EXP+12.w", a, 16), sp(G, "ECAP_AER+04.l", b, 16),
             sp(RP, "CAP_EXP+12.w", c, 16), sp(RP, "ECAP_AER+04.l", d, 16), xid());
    return o;
}

static uint32_t rd(uint32_t o) { return bar[o >> 2]; }
static void wr(uint32_t o, uint32_t v) { bar[o >> 2] = v; }
static int bad(uint32_t v) { return v == 0xFFFFFFFFu || (v & 0xFFFF0000u) == 0xBADF0000u; }

static int open_card(const char *arg, int rw)
{
    const char *sys = getenv("CMP_SYSFS"); char path[PATH_MAX], real[PATH_MAX], devid[16] = "";
    FILE *f; int fd;
    if (!sys || !*sys) sys = "/sys";
    snprintf(G, sizeof G, "%s", arg);
    for (char *c = G; *c; c++) *c = (char)tolower((unsigned char)*c);
    if (!valid_bdf(G)) { fprintf(stderr, "not a PCI address: %s\n", arg); return -1; }
    snprintf(path, sizeof path, "%s/bus/pci/devices/%s/device", sys, G);
    if (!(f = fopen(path, "r"))) { fprintf(stderr, "cannot open %s: %s\n", path, strerror(errno)); return -1; }
    if (!fgets(devid, sizeof devid, f)) devid[0] = 0;
    fclose(f);
    devid[strcspn(devid, " \r\n")] = 0;
    if (strcmp(devid, "0x20c2")) { if (rw) say("ABORT: not a 10de:20c2 card"); else fprintf(stderr, "not a 10de:20c2 card\n"); return -1; }
    snprintf(path, sizeof path, "%s/bus/pci/devices/%s", sys, G);
    if (realpath(path, real)) {
        char *parent = dirname(real);
        snprintf(RP, sizeof RP, "%s", basename(parent));
    }
    snprintf(path, sizeof path, "%s/bus/pci/devices/%s/resource0", sys, G);
    fd = open(path, (rw ? O_RDWR : O_RDONLY) | O_SYNC);
    if (fd < 0) { fprintf(stderr, "cannot open %s: %s\n", path, strerror(errno)); return -1; }
    void *m = mmap(NULL, MAP_LEN, rw ? PROT_READ | PROT_WRITE : PROT_READ, MAP_SHARED, fd, 0);
    close(fd);
    if (m == MAP_FAILED) { fprintf(stderr, "cannot map BAR0 of %s: %s\n", G, strerror(errno)); return -1; }
    bar = (volatile uint32_t *)m;
    return 0;
}

static int cmd_fuses(const char *arg)
{
    if (open_card(arg, 0)) return 1;
    uint32_t a = rd(0x820250), b = rd(0x820580), c = rd(0x82057C), d = rd(0x820520);
    printf("gen3_speed=%08x boot_gen3=%08x boot_gen23=%08x magic_d=%08x\n", a, b, c, d);
    return 0;
}

#define CYA_CLR ((1u << 0) | (1u << 2) | (1u << 3) | (1u << 13) | (1u << 23))
static uint32_t f0(uint32_t v) { return v | 0x1001u; }
static uint32_t f1(uint32_t v) { return (v | (1u << 11) | (1u << 13)) & ~((1u << 12) | (1u << 14) | 0xC0000000u); }
static uint32_t f2(uint32_t v) { return v & ~CYA_CLR; }
static uint32_t f3(uint32_t v) { return (v & ~0xFFu) | 0x14u; }
static uint32_t f4(uint32_t v) { return (v & ~0x3Fu) | 0x06u; }
static uint32_t f5(uint32_t v) { return (v & ~0x000F0000u) | (4u << 16); }
static uint32_t f6(uint32_t v) { return v & ~0x000C0000u; }
static const struct { const char *name; uint32_t reg; uint32_t (*f)(uint32_t); } STEPS[] = {
    { "VSEC_HIER 0x88610 |= 0x1001",                   0x88610, f0 },
    { "PRIV_MISC_1 0x8841C set 11,13 clr 12,14,30,31", 0x8841C, f1 },
    { "CYA_0 0x8C2C0 clr 0,2,3,13,23",                 0x8C2C0, f2 },
    { "88CE4 low byte = 0x14 (RMW)",                   0x88CE4, f3 },
    { "88CE0 bits 5:0 = 6",                            0x88CE0, f4 },
    { "PL_LINK_RATE 0x8C1C0 bits 19:16 = 4",           0x8C1C0, f5 },
    { "LINK_CONFIG_0 0x8C040 bits 19:18 = 0",          0x8C040, f6 },
};

/* 1 when a compute process is on the card (its bus "bb:00.0" in a compute-apps line), -1 when nvidia-smi cannot
 * tell (missing or failing: the Python original stopped there too, before any write), 0 otherwise */
static int compute_on_card(void)
{
    FILE *p = popen("nvidia-smi --query-compute-apps=gpu_bus_id --format=csv,noheader 2>/dev/null", "r");
    char l[256]; int hit = 0;
    if (!p) return -1;
    while (fgets(l, sizeof l, p)) {
        for (char *c = l; *c; c++) *c = (char)tolower((unsigned char)*c);
        if (strstr(l, G + 5)) hit = 1;
    }
    return pclose(p) == 0 ? hit : -1;
}

static int cmd_e1(const char *arg)
{
    char s0[16], p0[16], s[16], p[16], l[256], a[16], b[16];
    if (open_card(arg, 1)) return 1;
    if (!valid_bdf(RP)) { say("ABORT: no parent port for %s", G); return 1; }
    switch (compute_on_card()) {
    case 1: say("ABORT: a compute process is on the card"); return 1;
    case -1: say("ABORT: nvidia-smi did not answer, cannot rule out a compute process on the card"); return 1;
    }
    sp(G, "CAP_EXP+12.w", s0, 16); sp(RP, "CAP_EXP+12.w", p0, 16);
    if (hexv(s0) < 0 || hexv(p0) < 0 || (hexv(s0) & 15) != 3 || (hexv(p0) & 15) != 3) {
        say("ABORT: link not Gen3 at both ends (%s/%s)", s0, p0); return 1;
    }
    long W0 = (hexv(s0) >> 4) & 63, X0 = xid();
    uint32_t gen23 = rd(0x82057C), dsov = rd(0x820084);
    say("start %s port %s width x%ld: MAGIC_D %08x DSOV %08x GEN23 %08x LnkCap(int) %08x LnkCap2(int) %08x | %s",
        G, RP, W0, rd(0x820520), dsov, gen23, rd(0x88084), rd(0x880A4), link_s(l, sizeof l));
    if (gen23 != 0) {
        say("ABORT: PCIE_BOOT_GEN23_DISABLE reads %08x, not 0. On such a card write 7 halted the host. Burn its GEN23 record first.", gen23);
        return 1;
    }
    if (dsov == 0xFFFFFFFFu || (dsov & 0xFFFF0000u) == 0xBADF0000u || !(dsov & 1)) {
        say("ABORT: DISABLE_SW_OVERRIDE reads %08x; expected bit 0 set on a cold-booted card", dsov); return 1;
    }
    for (size_t i = 0; i < sizeof STEPS / sizeof STEPS[0]; i++) {
        uint32_t reg = STEPS[i].reg, old = rd(reg), new, back;
        if (bad(old)) { say("STOP before %s: read %08x", STEPS[i].name, old); return 2; }
        new = STEPS[i].f(old);
        if (new == old) { say("skip %s: already %08x", STEPS[i].name, old); continue; }
        say("-> %s: %08x -> %08x", STEPS[i].name, old, new);
        if (reg == 0x8C040) {
            setpci_w(RP, "CAP_EXP+30.w=0020:0020");
            setpci_w(G, "CAP_EXP+30.w=0020:0020");
            say("   HASD set: card LnkCtl2 %s port LnkCtl2 %s; writing LINK_CONFIG_0, then 3 s with no BAR0 access",
                sp(G, "CAP_EXP+30.w", a, 16), sp(RP, "CAP_EXP+30.w", b, 16));
            wr(reg, new); say("   stored (single 32-bit store); 3 s quiet");
            msleep(3000);
            sp(RP, "CAP_EXP+12.w", p, 16); sp(RP, "ECAP_AER+04.l", a, 16);
            say("   port check first: LnkSta %s UE %s", p, a);
            if (hexv(p) < 0 || (hexv(p) & 15) != 3 || strcmp(a, "00000000")) {
                say("STOP: port not healthy after write 7; not touching the card"); return 4;
            }
            back = rd(reg); msleep(500);
        } else {
            wr(reg, new); msleep(50); back = rd(reg); msleep(1000);
        }
        say("   readback %08x (%s) | %s", back, back == new ? "stuck" : "DID NOT STICK", link_s(l, sizeof l));
        sp(G, "CAP_EXP+12.w", s, 16); sp(RP, "CAP_EXP+12.w", p, 16);
        if (hexv(s) < 0 || hexv(p) < 0 || (hexv(s) & 15) != 3 || ((hexv(s) >> 4) & 63) != W0 || xid() != X0) {
            say("STOP after %s: link or Xid changed; no more writes", STEPS[i].name); return 3;
        }
    }
    {
        char c1[16], c2[16];
        say("done: LnkCap(int) %08x LnkCap2(int) %08x LnkCtl2(int) %08x | config LnkCap %s LnkCap2 %s | %s",
            rd(0x88084), rd(0x880A4), rd(0x880A8), sp(G, "CAP_EXP+0c.l", c1, 16), sp(G, "CAP_EXP+2c.l", c2, 16),
            link_s(l, sizeof l));
    }
    return 0;
}

int main(int argc, char **argv)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    if (argc == 3 && !strcmp(argv[1], "fuses")) return cmd_fuses(argv[2]);
    if (argc == 3 && !strcmp(argv[1], "e1")) return cmd_e1(argv[2]);
    fprintf(stderr, "usage: cmp-pcie-tool fuses|e1 <0000:bb:00.0>\n");
    return 1;
}
