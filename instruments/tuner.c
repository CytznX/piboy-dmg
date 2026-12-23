/* tuner - FM broadcast, aircraft-band and NOAA weather receiver for the HackRF.
 * RECEIVE ONLY.
 *
 *   tuner fm|air|wx [alsa-device]
 *
 * Driven by the keys joy2key sends for the gamepad: d-pad = arrows, A = Enter,
 * B = Esc, X = Space, Y = Tab, shoulders = PgUp/PgDn.
 *
 * Signal path: 2.4 Msps -> shift fs/4 -> FIR /10 -> 240 ksps
 *                FM:  discriminator -> FIR /5 -> de-emphasis -> 48 kHz mono
 *                AM:  FIR /5 -> envelope -> 48 kHz
 *                WX:  FIR /5 -> discriminator -> 48 kHz (narrow FM)
 * The radio is tuned 600 kHz (fs/4) below the station, because the HackRF puts
 * a DC spike at its centre frequency.
 *
 * gcc -O3 -ffast-math -o tuner tuner.c -lhackrf -lasound -lm -lpthread
 */
#include <alsa/asoundlib.h>
#include <libhackrf/hackrf.h>
#include <math.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#define FS      2400000
#define BLK     48000                   /* 20 ms at FS */
#define N1      (BLK / 10)              /* at 240 k */
#define N2      (N1 / 5)                /* at 48 k */
#define T1      200
#define T2      200
#define NFFT    2048
#define RINGSZ  (BLK * 2 * 30)          /* 600 ms of int8 IQ */
#define OFFSET  0.6                     /* MHz, = FS/4 */

/* ---- radio -> ring ------------------------------------------------------ */
static hackrf_device *dev;
static int8_t ring[RINGSZ];
static size_t rhead, rfill;
static int rskip;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cv = PTHREAD_COND_INITIALIZER;
static volatile sig_atomic_t quit;

static int rx_cb(hackrf_transfer *t)
{
    size_t n = t->valid_length, first;

    pthread_mutex_lock(&mu);
    if (rskip > 0)
        rskip--;
    else if (rfill + n <= RINGSZ) {     /* full: drop this one, keep going */
        first = RINGSZ - rhead < n ? RINGSZ - rhead : n;
        memcpy(ring + rhead, t->buffer, first);
        memcpy(ring, t->buffer + first, n - first);
        rhead = (rhead + n) % RINGSZ;
        rfill += n;
    }
    pthread_cond_signal(&cv);
    pthread_mutex_unlock(&mu);
    return 0;
}

static int get_block(int8_t *out)       /* 0 = nothing for a second */
{
    struct timespec ts;
    size_t tail, first;

    clock_gettime(CLOCK_REALTIME, &ts);
    ts.tv_sec += 1;
    pthread_mutex_lock(&mu);
    while (rfill < BLK * 2)
        if (pthread_cond_timedwait(&cv, &mu, &ts)) {
            pthread_mutex_unlock(&mu);
            return 0;
        }
    tail = (rhead + RINGSZ - rfill) % RINGSZ;
    first = RINGSZ - tail < BLK * 2 ? RINGSZ - tail : BLK * 2;
    memcpy(out, ring + tail, first);
    memcpy(out + first, ring, BLK * 2 - first);
    rfill -= BLK * 2;
    pthread_mutex_unlock(&mu);
    return 1;
}

/* ---- DSP ---------------------------------------------------------------- */
static float h1[T1], hfm[T2], ham[T2];
static float i1[T1 + BLK], q1[T1 + BLK];        /* history + block */
static float i2[T2 + N1], q2[T2 + N1];
static float audio[N2];
static float mod_rms;                           /* AM modulation depth */
static int wx;                                  /* narrow FM on the AM path */

static void lowpass(float *h, int n, double cut)        /* cut = f/fs */
{
    double sum = 0;
    for (int i = 0; i < n; i++) {
        double x = i - (n - 1) / 2.0;
        double s = x == 0 ? 2 * cut : sin(2 * M_PI * cut * x) / (M_PI * x);
        h[i] = s * (0.54 - 0.46 * cos(2 * M_PI * i / (n - 1)));
        sum += h[i];
    }
    for (int i = 0; i < n; i++)
        h[i] /= sum;
}

static float dot(const float *a, const float *b, int n)
{
    float s = 0;
    for (int i = 0; i < n; i++)
        s += a[i] * b[i];
    return s;
}

static void demod(const int8_t *iq, int fm)
{
    static float pi_, pq_, de, carrier;
    float e = 0;

    memmove(i1, i1 + BLK, T1 * sizeof *i1);
    memmove(q1, q1 + BLK, T1 * sizeof *q1);
    for (int n = 0; n < BLK; n += 4) {          /* times (-j)^n */
        float *i = i1 + T1 + n, *q = q1 + T1 + n;
        const int8_t *s = iq + 2 * n;
        i[0] =  s[0]; q[0] =  s[1];
        i[1] =  s[3]; q[1] = -s[2];
        i[2] = -s[4]; q[2] = -s[5];
        i[3] = -s[7]; q[3] =  s[6];
    }
    memmove(i2, i2 + N1, T2 * sizeof *i2);
    memmove(q2, q2 + N1, T2 * sizeof *q2);
    for (int n = 0; n < N1; n++) {
        float i = dot(i1 + n * 10 + 10, h1, T1), q = dot(q1 + n * 10 + 10, h1, T1);
        if (fm) {                       /* i2 holds the discriminator output */
            i2[T2 + n] = atan2f(q * pi_ - i * pq_, i * pi_ + q * pq_);
            pi_ = i; pq_ = q;
        } else {
            i2[T2 + n] = i; q2[T2 + n] = q;
        }
    }
    for (int n = 0; n < N2; n++) {
        float a = dot(i2 + n * 5 + 5, fm ? hfm : ham, T2);
        if (fm) {
            de += (a - de) * 0.2425f;           /* 75 us, US de-emphasis */
            audio[n] = de * 0.35f;              /* 75 kHz deviation = 0.69 */
        } else if (wx) {
            float b = dot(q2 + n * 5 + 5, ham, T2);
            de += (atan2f(b * pi_ - a * pq_, a * pi_ + b * pq_) - de) * 0.2425f;
            pi_ = a; pq_ = b;
            audio[n] = de * 0.9f;               /* 5 kHz deviation = 0.65 */
        } else {
            /* Dividing by the carrier level doubles as the volume control:
             * near and far aircraft come out equally loud. */
            float b = dot(q2 + n * 5 + 5, ham, T2), m = sqrtf(a * a + b * b);
            carrier += (m - carrier) * (m > 2 * carrier ? 0.05f : 0.0005f);
            a = carrier > 0 ? (m - carrier) / carrier : 0;
            a = a > 1 ? 1 : a < -1 ? -1 : a;
            e += a * a;
            audio[n] = a * 0.7f;
        }
    }
    mod_rms = sqrtf(e / N2);
}

/* ---- spectrum: signal levels for the meter, seek and scan --------------- */
static float spec[NFFT], sfloor;
static int nspec;
static double centre;                           /* MHz the radio is tuned to */

static void fft(float *re, float *im)
{
    for (int i = 1, j = 0; i < NFFT; i++) {
        int b = NFFT >> 1;
        for (; j & b; b >>= 1) j ^= b;
        j ^= b;
        if (i < j) {
            float t = re[i]; re[i] = re[j]; re[j] = t;
            t = im[i]; im[i] = im[j]; im[j] = t;
        }
    }
    static float c[NFFT / 2], s[NFFT / 2];
    if (c[0] == 0)
        for (int i = 0; i < NFFT / 2; i++) {
            c[i] = cos(2 * M_PI * i / NFFT); s[i] = -sin(2 * M_PI * i / NFFT);
        }
    for (int len = 2; len <= NFFT; len <<= 1)
        for (int i = 0; i < NFFT; i += len)
            for (int k = 0; k < len / 2; k++) {
                int a = i + k, b = a + len / 2, w = k * (NFFT / len);
                float x = re[b] * c[w] - im[b] * s[w], y = re[b] * s[w] + im[b] * c[w];
                re[b] = re[a] - x; im[b] = im[a] - y;
                re[a] += x; im[a] += y;
            }
}

static int cmpf(const void *a, const void *b)
{
    float x = *(const float *)a, y = *(const float *)b;
    return (x > y) - (x < y);
}

static void spectrum(const int8_t *iq)
{
    static float win[NFFT], re[NFFT], im[NFFT], sorted[NFFT];
    float acc[NFFT] = {0}, k;

    if (win[1] == 0)
        for (int i = 0; i < NFFT; i++)
            win[i] = 0.5 - 0.5 * cos(2 * M_PI * i / NFFT);
    for (int b = 0; b < 8; b++) {
        const int8_t *s = iq + 2 * b * (BLK / 8);
        for (int i = 0; i < NFFT; i++) {
            re[i] = s[2 * i] * win[i]; im[i] = s[2 * i + 1] * win[i];
        }
        fft(re, im);
        for (int i = 0; i < NFFT; i++)          /* DC in the middle */
            acc[(i + NFFT / 2) % NFFT] += re[i] * re[i] + im[i] * im[i];
    }
    nspec++;
    k = nspec < 4 ? 1.0f / nspec : 0.25f;
    for (int i = 0; i < NFFT; i++)
        spec[i] += (acc[i] - spec[i]) * k;
    /* Middle 70% only: the analogue filter rolls off towards the edges. A low
     * percentile, not the median, since FM stations can fill half the view. */
    int lo = NFFT * 15 / 100, n = NFFT * 70 / 100;
    memcpy(sorted, spec + lo, n * sizeof *sorted);
    qsort(sorted, n, sizeof *sorted, cmpf);
    sfloor = sorted[n / 4] + 1e-9f;
}

static float level(double mhz, double half)     /* dB above the noise floor */
{
    int a = lrint(NFFT / 2 + (mhz - half - centre) * 1e6 * NFFT / FS);
    int b = lrint(NFFT / 2 + (mhz + half - centre) * 1e6 * NFFT / FS);
    float s = 0;
    if (a < 0 || b >= NFFT)
        return -99;
    for (int i = a; i <= b; i++)
        s += spec[i];
    return 10 * log10f(s / (b - a + 1) / sfloor + 1e-9f);
}

/* ---- audio out ---------------------------------------------------------- */
static snd_pcm_t *pcm;

static void play(int muted)
{
    static int16_t out[N2], hush[N2 * 8];
    static float gain;                          /* ramps, so no clicks */

    for (int i = 0; i < N2; i++) {
        float v;
        gain += ((muted ? 0 : 1) - gain) * 0.005f;
        v = audio[i] * gain * 32767;
        out[i] = v > 32767 ? 32767 : v < -32767 ? -32767 : v;
    }
    /* Prefill 160 ms: the radio delivers in 55 ms lumps. */
    if (snd_pcm_state(pcm) != SND_PCM_STATE_RUNNING) {
        snd_pcm_prepare(pcm);
        snd_pcm_writei(pcm, hush, N2 * 8);
        snd_pcm_start(pcm);             /* default is to wait for a full buffer */
    }
    if (snd_pcm_writei(pcm, out, N2) < 0)
        snd_pcm_prepare(pcm);
}

/* ---- tuning, seek, scan ------------------------------------------------- */
#define MAXSKIP 200
static int fm;
static double freq, lo, hi, step;
static int gain = 32, squelch = 15;
static int used;                                /* gain in force, if lower */
static enum { LISTEN, SEEK, SCAN } state;
static int scanning, dir, hop, hops;            /* scanning: resume after a call */
static double cand, seek_from, skips[MAXSKIP], heard[6];
static int nskips, nheard;
static double quiet_since, open_since;
static float snr, mod_avg;

static double now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static void set_gain(int g)     /* LNA goes in 8s, VGA in 2s */
{
    int lna = g * 2 / 3 / 8 * 8;
    if (lna > 40) lna = 40;
    used = g;
    hackrf_set_lna_gain(dev, lna);
    hackrf_set_vga_gain(dev, (g - lna) & ~1);
}

static void settle(void)        /* forget what was heard before a change */
{
    pthread_mutex_lock(&mu);
    rhead = rfill = 0;
    rskip = 2;                  /* the transfer in flight, and one to settle */
    pthread_mutex_unlock(&mu);
    memset(spec, 0, sizeof spec);
    nspec = 0;
}

/* A strong local station needs far less gain than the rest of the band, and an
 * overloaded receiver invents stations. Back off until it fits; the next
 * retune starts again from the chosen gain. */
static int overloaded(const int8_t *iq)
{
    int n = 0;
    for (int i = 0; i < BLK * 2; i++)
        n += iq[i] >= 127 || iq[i] <= -127;
    if (n < BLK * 2 / 1000 || used <= 8)
        return 0;
    set_gain(used - (n > BLK / 5 ? 16 : 8) < 8 ? 8 : used - (n > BLK / 5 ? 16 : 8));
    settle();
    return 1;
}

static void retune(double c)
{
    centre = c;
    hackrf_set_freq(dev, llrint(c * 1e6));
    if (used != gain)
        set_gain(gain);
    settle();
}

static void listen_to(double f)
{
    if (f < lo - 1e-6) f = hi;
    if (f > hi + 1e-6) f = lo;
    freq = f;
    state = LISTEN;
    snr = 0; mod_avg = 1;
    quiet_since = open_since = now();
    retune(f - OFFSET);
}

/* Centres sit half a channel off the grid, so the DC spike misses every one. */
static void scan_hop(void)
{
    state = SCAN;
    if (lo + 1.5 * hop > hi)
        hop = 0;
    retune(lo + 0.7375 + 1.5 * hop);
}

static void seek_hop(void)
{
    state = SEEK;
    retune(cand + dir * 0.5);
}

static int skipped(double f)
{
    /* The HackRF's own clock leaks in at multiples of 10 MHz. */
    if (fabs(f - 10 * rint(f / 10)) < 0.01)
        return 1;
    for (int i = 0; i < nskips; i++)
        if (fabs(skips[i] - f) < 0.001)
            return 1;
    return 0;
}

static void skip_freq(void)
{
    if (nskips < MAXSKIP)
        skips[nskips++] = freq;
}

static void scan_eval(void)
{
    double best = 0;
    float top = squelch;

    for (double f = lo + step * ceil((centre - 0.75 - lo) / step); f < centre + 0.75; f += step) {
        float l = level(f, 0.004);
        if (f <= hi + 1e-6 && l > top && !skipped(f)) {
            top = l; best = f;
        }
    }
    if (best) {
        listen_to(best);
        if (!nheard || fabs(heard[0] - best) > 0.001) {
            memmove(heard + 1, heard, 5 * sizeof *heard);
            heard[0] = best;
            if (nheard < 6) nheard++;
        }
    } else {
        hop++;
        scan_hop();
    }
}

/* A strong station also shows up 2.4 MHz (one FS) away, as a ghost that is only
 * there when the radio is tuned to the side nearer the real one. So a find has
 * to be there from both sides. */
static int checking;

static void seek_eval(void)
{
    if (checking) {
        if (level(cand, 0.075) > 6) {
            if (checking++ == 1)
                retune(cand - OFFSET);
            else {
                checking = 0;
                listen_to(cand);
            }
            return;
        }
        checking = 0;
        cand += dir * step;
        seek_hop();
        return;
    }
    for (; fabs(cand - centre) < 0.65; cand += dir * step) {
        float l;
        if (cand < lo - 1e-6 || cand > hi + 1e-6)
            break;
        l = level(cand, 0.075);
        if (l > 6 && l > level(cand - step, 0.075) && l > level(cand + step, 0.075)) {
            checking = 1;
            retune(cand + OFFSET);
            return;
        }
    }
    if (cand < lo - 1e-6) cand = hi;
    if (cand > hi + 1e-6) cand = lo;
    if (++hops > 24)                            /* once round, nothing found */
        listen_to(seek_from);
    else
        seek_hop();
}

static void seek(int d)
{
    dir = d; hops = checking = 0; seek_from = freq;
    cand = freq + d * step;
    if (cand < lo - 1e-6) cand = hi;
    if (cand > hi + 1e-6) cand = lo;
    seek_hop();
}

static void strongest(void)     /* all seven weather channels fit in one view */
{
    double best = freq;
    for (double f = lo; f < hi + 1e-6; f += step)
        if (level(f, 0.006) > level(best, 0.006))
            best = f;
    if (fabs(best - freq) > 1e-6)
        listen_to(best);
}

/* ---- screen ------------------------------------------------------------- */
static const char *digit[11][5] = {
    {"###","# #","# #","# #","###"}, {"  #","  #","  #","  #","  #"},
    {"###","  #","###","#  ","###"}, {"###","  #","###","  #","###"},
    {"# #","# #","###","  #","  #"}, {"###","#  ","###","  #","###"},
    {"###","#  ","###","# #","###"}, {"###","  #","  #","  #","  #"},
    {"###","# #","###","# #","###"}, {"###","# #","###","  #","###"},
    {" "," "," "," ","#"} };

static void draw(int open)
{
    char num[16];
    int bar = snr < 0 ? 0 : snr > 40 ? 40 : snr;

    /* The status bar covers the first two rows. */
    printf("\033[H\033[K\r\n\033[K\r\n\033[1;36m  %s\033[0m\033[K\r\n\033[K\r\n",
           fm ? "FM RADIO" : wx ? "WEATHER RADIO" : "AIRCRAFT RADIO");
    snprintf(num, sizeof num, fm ? "%.1f" : "%.3f", state == LISTEN ? freq : centre);
    for (int r = 0; r < 5; r++) {
        printf("    %s", state == LISTEN && open ? "\033[42m" : "\033[47m");
        for (char *p = num; *p; p++) {
            for (const char *s = digit[*p == '.' ? 10 : *p - '0'][r]; *s; s++)
                printf(*s == '#' ? "\033[7m\033[27m  " : "\033[49m  %s",
                       state == LISTEN && open ? "\033[42m" : "\033[47m");
            printf("\033[49m  %s", state == LISTEN && open ? "\033[42m" : "\033[47m");
        }
        printf("\033[0m\033[K\r\n");
    }
    printf("\033[K\r\n    Signal  [%.*s%*s] %3.0f dB\033[K\r\n", bar,
           "########################################", 40 - bar, "", state == LISTEN ? snr : 0);
    printf("    %s\033[K\r\n\033[K\r\n",
           state == SEEK ? "Seeking..." : state == SCAN ? "Scanning for voices..." :
           scanning && open ? "Scan paused on a call" : open ? "Playing" : "Quiet");
    if (fm)
        printf("    Gain %d%s\033[K\r\n\033[K\r\n"
               "    Left/Right  tune          Up/Down  next station\033[K\r\n"
               "    Shoulders   gain          B        exit\033[K\r\n", used,
               used < gain ? "  (lowered for a strong station)" : "");
    else if (wx)
        printf("    Gain %d    Squelch %d dB\033[K\r\n\033[K\r\n"
               "    A           strongest     Left/Right  tune\033[K\r\n"
               "    Y           squelch       Shoulders   gain\033[K\r\n"
               "    B           exit\033[K\r\n", gain, squelch);
    else {
        printf("    Gain %d    Squelch %d dB    Skipped %d\033[K\r\n    Heard: ",
               gain, squelch, nskips);
        for (int i = 0; i < nheard; i++)
            printf(" %.3f", heard[i]);
        printf("\033[K\r\n\033[K\r\n"
               "    A           scan on/off   Left/Right  tune\033[K\r\n"
               "    X           skip this     Up/Down     +/- 1 MHz\033[K\r\n"
               "    Y           squelch       Shoulders   gain\033[K\r\n"
               "    B           exit\033[K\r\n");
    }
    printf("\033[J");
    fflush(stdout);
}

/* ---- input -------------------------------------------------------------- */
enum { K_NONE, K_UP, K_DOWN, K_LEFT, K_RIGHT, K_A, K_B, K_X, K_Y, K_PGUP, K_PGDN };

static int rdch(int ms)
{
    struct pollfd p = { 0, POLLIN, 0 };
    unsigned char c;
    if (poll(&p, 1, ms) <= 0)
        return -1;
    if (read(0, &c, 1) != 1) {                  /* terminal went away */
        quit = 1;
        return -1;
    }
    return c;
}

static int key(void)
{
    int c = rdch(0);
    switch (c) {
    case '\r': case '\n': return K_A;
    case ' ':  return K_X;
    case '\t': return K_Y;
    case 27:   break;
    default:   return K_NONE;
    }
    c = rdch(30);                               /* bare Esc, or a sequence? */
    if (c != '[' && c != 'O')
        return K_B;
    switch (rdch(30)) {
    case 'A': return K_UP;
    case 'B': return K_DOWN;
    case 'C': return K_RIGHT;
    case 'D': return K_LEFT;
    case '5': rdch(30); return K_PGUP;
    case '6': rdch(30); return K_PGDN;
    }
    return K_NONE;
}

static void handle(int k)
{
    double base = state == LISTEN ? freq : fm ? seek_from : lo + step * rint((centre - lo) / step);

    switch (k) {
    case K_B: quit = 1; break;
    case K_LEFT:  scanning = 0; listen_to(base - step); break;
    case K_RIGHT: scanning = 0; listen_to(base + step); break;
    case K_UP: case K_DOWN:
        if (fm) {
            if (state == LISTEN) seek(k == K_UP ? 1 : -1);
        } else if (!wx) {
            scanning = 0;
            listen_to(base + (k == K_UP ? 1 : -1));
        }
        break;
    case K_A:
        if (fm) break;
        if (wx) { strongest(); break; }
        scanning = !scanning;
        if (scanning) scan_hop(); else listen_to(base);
        break;
    case K_X:
        if (fm || wx || state != LISTEN) break;
        skip_freq();
        if (scanning) scan_hop();
        break;
    case K_Y: squelch = squelch >= 30 ? 5 : squelch + 5; break;
    case K_PGUP: if (gain < 90) gain += 6; set_gain(gain); break;
    case K_PGDN: if (gain > 8)  gain -= 6; set_gain(gain); break;
    }
}

#ifndef TUNER_TEST
static struct termios saved;
static void restore(void)
{
    tcsetattr(0, TCSANOW, &saved);
    printf("\033[0m\033[?25h\033[?1l\033[2J\033[H");
    fflush(stdout);
}
static void on_sig(int s) { (void)s; quit = 1; }

int main(int argc, char **argv)
{
    static int8_t iq[BLK * 2];
    struct termios t;
    char path[256];
    FILE *f;
    int e, tick = 0, tuned = 0;

    if (argc < 2 || (strcmp(argv[1], "fm") && strcmp(argv[1], "air") && strcmp(argv[1], "wx"))) {
        fprintf(stderr, "usage: tuner fm|air|wx [alsa-device]\n");
        return 2;
    }
    fm = !strcmp(argv[1], "fm");
    wx = !strcmp(argv[1], "wx");
    lo = fm ? 87.9 : wx ? 162.4 : 118.0;
    hi = fm ? 107.9 : wx ? 162.55 : 136.975;
    step = fm ? 0.2 : 0.025;
    freq = fm ? 91.5 : wx ? 162.4 : 121.5;
    if (fm || wx) gain = 70;            /* overloaded() brings it down when needed */
    if (wx) squelch = 5;
    snprintf(path, sizeof path, "%s/radio/.last_%s", getenv("HOME") ?: ".", argv[1]);
    if ((f = fopen(path, "r"))) {
        double v;
        if (fscanf(f, "%lf %d", &v, &gain) == 2 && v >= lo && v <= hi)
            freq = lo + step * rint((v - lo) / step);
        fclose(f);
        if (gain < 8 || gain > 92) gain = 32;
    }
    lowpass(h1, T1, 100e3 / FS);
    lowpass(hfm, T2, 15e3 / 240e3);
    lowpass(ham, T2, (wx ? 8e3 : 5e3) / 240e3);

    if ((e = snd_pcm_open(&pcm, argc > 2 ? argv[2] : "default", SND_PCM_STREAM_PLAYBACK, 0)) < 0 ||
        (e = snd_pcm_set_params(pcm, SND_PCM_FORMAT_S16, SND_PCM_ACCESS_RW_INTERLEAVED,
                                1, 48000, 1, 300000)) < 0) {
        fprintf(stderr, "audio: %s\n", snd_strerror(e));
        return 1;
    }
    if ((e = hackrf_init()) || (e = hackrf_open(&dev)) ||
        (e = hackrf_set_sample_rate(dev, FS)) ||
        (e = hackrf_set_baseband_filter_bandwidth(dev, 1750000)) ||
        (e = hackrf_set_amp_enable(dev, 0)) || (e = hackrf_set_antenna_enable(dev, 0))) {
        fprintf(stderr, "HackRF: %s\n", hackrf_error_name(e));
        return 1;
    }
    set_gain(gain);
    listen_to(freq);
    if ((e = hackrf_start_rx(dev, rx_cb, NULL))) {
        fprintf(stderr, "HackRF: %s\n", hackrf_error_name(e));
        return 1;
    }

    signal(SIGINT, on_sig); signal(SIGTERM, on_sig); signal(SIGHUP, on_sig);
    tcgetattr(0, &saved);
    t = saved;
    cfmakeraw(&t);
    tcsetattr(0, TCSANOW, &t);
    atexit(restore);
    printf("\033[2J\033[?25l\033[?1h");

    e = 0;
    while (!quit) {
        int k, open = 0;

        while ((k = key()) != K_NONE)
            handle(k);
        if (!get_block(iq)) {
            if (++e == 3) break;                /* unplugged */
            continue;
        }
        e = 0;
        if (overloaded(iq))
            continue;
        spectrum(iq);
        if (state == LISTEN) {
            demod(iq, fm);
            snr = level(freq, fm ? 0.075 : wx ? 0.006 : 0.004);
            if (wx && nspec == 10 && !tuned++) strongest();
            open = fm || snr > squelch;
            play(!open);
            if (open) quiet_since = now();
            if (scanning) {
                /* A near-steady carrier is interference, not a voice. Measured
                 * here: supply hum sits at 0.06, speech well above 0.1. */
                mod_avg += (mod_rms - mod_avg) * 0.02f;
                if (now() - open_since > 4 && open && mod_avg < 0.09f) {
                    skip_freq();
                    scan_hop();
                } else if (now() - quiet_since > 2.5) {
                    hop++;
                    scan_hop();
                }
            }
        } else if (nspec >= 2) {
            if (state == SCAN) scan_eval(); else seek_eval();
        }
        if (++tick % 5 == 0)
            draw(open);
    }
    hackrf_stop_rx(dev);
    hackrf_close(dev);
    hackrf_exit();
    snd_pcm_close(pcm);
    if ((f = fopen(path, "w"))) {
        fprintf(f, "%.3f %d\n", state == LISTEN ? freq : fm ? seek_from : 121.5, gain);
        fclose(f);
    }
    if (e) {
        restore();
        fprintf(stderr, "HackRF stopped sending data\n");
        return 1;
    }
    return 0;
}
#endif
