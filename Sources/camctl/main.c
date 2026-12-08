// camctl: UVCカメラ（既定: Anker PowerConf C200）のコマンドライン制御ツール。
//
// usage:
//   camctl                      全コントロールの現在値を表示（status と同じ）
//   camctl status
//   camctl info                 カメラの構成（インターフェース、ユニット）を表示
//   camctl get <name>
//   camctl set <name> <value>   範囲チェックして書き込み、読み戻して表示
//   camctl wb                   ホワイトバランスの状態を表示
//   camctl wb auto              自動WBに戻す
//   camctl wb lock              今の値で固定する
//   camctl wb <kelvin>          自動を切って色温度を指定（例: camctl wb 6000）
//   camctl wb +N | -N           今の値からN ケルビンずらして固定（+で暖かく）
//
// 環境変数 CAMCTL_VID / CAMCTL_PID で対象デバイスを変更できる。
//
// 注意: メニューバーアプリ WebcamTools が動いている間は、アプリが自分の設定を
// 守る。camctl で変えた値は数秒でアプリの設定に戻される。

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "CUVC.h"

static cuvc_device_t *g_dev = NULL;

static int cmd_status(void) {
    printf("%-32s %8s %8s %8s %8s\n", "control", "cur", "min", "max", "default");
    for (int i = 0; i < cuvc_control_count(); i++) {
        const cuvc_control_t *c = cuvc_control_at(i);
        if (!cuvc_supported(g_dev, c)) continue;
        long v = 0;
        printf("%-32s", c->name);
        if (cuvc_get(g_dev, c, CUVC_REQ_CUR, &v) == 0) printf(" %8ld", v); else printf(" %8s", "ERR");
        if (c->ranged) {
            if (cuvc_get(g_dev, c, CUVC_REQ_MIN, &v) == 0) printf(" %8ld", v); else printf(" %8s", "ERR");
            if (cuvc_get(g_dev, c, CUVC_REQ_MAX, &v) == 0) printf(" %8ld", v); else printf(" %8s", "ERR");
        } else {
            printf(" %8s %8s", "-", "-");
        }
        if (cuvc_get(g_dev, c, CUVC_REQ_DEF, &v) == 0) printf(" %8ld", v); else printf(" %8s", "ERR");
        printf("\n");
    }
    return 0;
}

static const cuvc_control_t *lookup(const char *name) {
    const cuvc_control_t *c = cuvc_find_control(name);
    if (!c || !cuvc_supported(g_dev, c)) {
        fprintf(stderr, "ERROR: このカメラにないコントロール: %s\n", name);
        return NULL;
    }
    return c;
}

static int cmd_get(const char *name) {
    const cuvc_control_t *c = lookup(name);
    if (!c) return 1;
    long v = 0;
    int kr = cuvc_get(g_dev, c, CUVC_REQ_CUR, &v);
    if (kr != 0) { fprintf(stderr, "ERROR: 読み取り失敗 %s (0x%08x)\n", name, kr); return 1; }
    printf("%s = %ld\n", name, v);
    return 0;
}

static int do_set(const cuvc_control_t *c, long v) {
    if (c->ranged) {
        long mn = 0, mx = 0;
        if (cuvc_get(g_dev, c, CUVC_REQ_MIN, &mn) == 0 && cuvc_get(g_dev, c, CUVC_REQ_MAX, &mx) == 0) {
            if (v < mn || v > mx) {
                fprintf(stderr, "ERROR: %s は %ld〜%ld の範囲。指定値 %ld は範囲外\n", c->name, mn, mx, v);
                return 1;
            }
        }
    }
    int kr = cuvc_set(g_dev, c, v);
    if (kr != 0) { fprintf(stderr, "ERROR: 書き込み失敗 %s=%ld (0x%08x)\n", c->name, v, kr); return 1; }
    long back = 0;
    kr = cuvc_get(g_dev, c, CUVC_REQ_CUR, &back);
    if (kr != 0) { fprintf(stderr, "ERROR: 読み戻し失敗 %s (0x%08x)\n", c->name, kr); return 1; }
    printf("%s = %ld%s\n", c->name, back, back == v ? "" : "  (指定値と違う)");
    return 0;
}

static int cmd_set(const char *name, const char *value) {
    const cuvc_control_t *c = lookup(name);
    if (!c) return 1;
    char *end = NULL;
    long v = strtol(value, &end, 0);
    if (!end || *end || end == value) { fprintf(stderr, "ERROR: 数値じゃない: %s\n", value); return 1; }
    return do_set(c, v);
}

static int cmd_wb(const char *arg) {
    const cuvc_control_t *ca = cuvc_find_control("white_balance_temperature_auto");
    const cuvc_control_t *ct = cuvc_find_control("white_balance_temperature");
    if (!cuvc_supported(g_dev, ca) || !cuvc_supported(g_dev, ct)) {
        fprintf(stderr, "ERROR: このカメラはWB制御に対応してない\n");
        return 1;
    }
    long a = 0, t = 0, mn = 0, mx = 0;
    int kr = cuvc_get(g_dev, ca, CUVC_REQ_CUR, &a);
    if (kr == 0) kr = cuvc_get(g_dev, ct, CUVC_REQ_CUR, &t);
    if (kr == 0) kr = cuvc_get(g_dev, ct, CUVC_REQ_MIN, &mn);
    if (kr == 0) kr = cuvc_get(g_dev, ct, CUVC_REQ_MAX, &mx);
    if (kr != 0) { fprintf(stderr, "ERROR: WBの読み取り失敗 (0x%08x)\n", kr); return 1; }

    if (!arg) {
        printf("wb: %s, %ldK (範囲 %ld〜%ldK)\n", a ? "auto" : "manual", t, mn, mx);
        return 0;
    }
    if (strcmp(arg, "auto") == 0) return do_set(ca, 1);

    long target;
    if (strcmp(arg, "lock") == 0) {
        target = t;
    } else {
        char *end = NULL;
        long n = strtol(arg, &end, 10);
        if (!end || *end || end == arg) { fprintf(stderr, "ERROR: wb の引数が不明: %s\n", arg); return 1; }
        target = (arg[0] == '+' || arg[0] == '-') ? t + n : n;
    }
    if (target < mn) { printf("note: %ldK は下限より低い。%ldK に丸める\n", target, mn); target = mn; }
    if (target > mx) { printf("note: %ldK は上限より高い。%ldK に丸める\n", target, mx); target = mx; }
    if (a && do_set(ca, 0) != 0) return 1;
    return do_set(ct, target);
}

static void usage(void) {
    fprintf(stderr,
            "usage: camctl [status | info | get <name> | set <name> <value> | wb [auto|lock|<kelvin>|+N|-N]]\n");
}

int main(int argc, char **argv) {
    int vid = 0x291A, pid = 0x3369;
    const char *e;
    if ((e = getenv("CAMCTL_VID"))) vid = (int)strtol(e, NULL, 0);
    if ((e = getenv("CAMCTL_PID"))) pid = (int)strtol(e, NULL, 0);

    const char *cmd = argc >= 2 ? argv[1] : "status";
    g_dev = cuvc_open(vid, pid, strcmp(cmd, "info") == 0);
    if (!g_dev) {
        fprintf(stderr, "ERROR: %s\n", cuvc_last_error());
        return 1;
    }

    int rc;
    if (strcmp(cmd, "status") == 0) rc = cmd_status();
    else if (strcmp(cmd, "info") == 0) rc = 0;
    else if (strcmp(cmd, "get") == 0 && argc == 3) rc = cmd_get(argv[2]);
    else if (strcmp(cmd, "set") == 0 && argc == 4) rc = cmd_set(argv[2], argv[3]);
    else if (strcmp(cmd, "wb") == 0 && argc <= 3) rc = cmd_wb(argc == 3 ? argv[2] : NULL);
    else { usage(); rc = 2; }

    cuvc_close(g_dev);
    return rc;
}
