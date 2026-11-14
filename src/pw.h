#pragma once
/* Thin PipeWire glue for bar (see pw.c). */

struct bar_pw;

/* available: a default sink is bound; pct: cubic volume 0..150; muted: 0/1 */
typedef void (*bar_pw_cb)(void *data, int available, int pct, int muted);

struct bar_pw *bar_pw_new(bar_pw_cb cb, void *data);
int bar_pw_fd(struct bar_pw *p);
/* Non-blocking iteration. Returns -1 when the daemon connection is gone. */
int bar_pw_dispatch(struct bar_pw *p);
/* Initial state is known (or the daemon failed). */
int bar_pw_ready(struct bar_pw *p);
void bar_pw_set_volume(struct bar_pw *p, int pct);
void bar_pw_set_mute(struct bar_pw *p, int mute);
void bar_pw_destroy(struct bar_pw *p);
