/*
 * Thin PipeWire glue for bar. PipeWire's client API is built from `static inline`
 * vtable helpers and SPA pod builder macros that translate-c cannot handle, so this
 * file exposes a handful of plain functions instead.
 *
 * It runs on bar's own thread: pw_loop_get_fd() goes into bar's epoll set and
 * bar_pw_dispatch() iterates the loop without blocking. No pw_thread_loop.
 *
 * Tracks the default sink (metadata "default.audio.sink"), its channelVolumes and mute
 * from the node's Props param, and sets them the same way.
 */
#include "pw.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#include <pipewire/pipewire.h>
#include <pipewire/extensions/metadata.h>
#include <spa/param/props.h>
#include <spa/pod/builder.h>
#include <spa/pod/iter.h>
#include <spa/pod/parser.h>
#include <spa/utils/json.h>

#include <stdio.h>
static int pw_debug = -1;
#define DBG(...) do { if (pw_debug < 0) pw_debug = getenv("BAR_PW_DEBUG") != NULL; if (pw_debug) fprintf(stderr, "pw: " __VA_ARGS__); } while (0)

#define MAX_NODES 64
#define MAX_CH 16

struct node_entry {
	uint32_t id;
	char name[128];
};

struct bar_pw {
	struct pw_loop *loop;
	struct pw_context *context;
	struct pw_core *core;
	struct spa_hook core_listener;
	struct pw_registry *registry;
	struct spa_hook registry_listener;

	struct pw_metadata *metadata;
	struct spa_hook metadata_listener;
	uint32_t metadata_id;

	struct node_entry nodes[MAX_NODES];
	int n_nodes;
	char default_sink[128];

	struct pw_node *sink;
	struct spa_hook sink_listener;
	uint32_t sink_id;

	float volumes[MAX_CH];
	uint32_t n_ch;
	int muted;
	int have_props;
	int failed;
	/* Initial state known: sink Props arrived, or the sync after the registry
	 * and metadata dump completed without a usable sink. */
	int ready;
	int sync_seq;
	int sync_phase;

	bar_pw_cb cb;
	void *data;
};

static void notify(struct bar_pw *p)
{
	DBG("notify sink=%p props=%d ch=%u muted=%d\n", (void*)p->sink, p->have_props, p->n_ch, p->muted);
	if (!p->cb)
		return;
	if (!p->sink || !p->have_props || p->n_ch == 0) {
		p->cb(p->data, 0, 0, 0);
		return;
	}
	float max = 0;
	for (uint32_t i = 0; i < p->n_ch; i++)
		if (p->volumes[i] > max)
			max = p->volumes[i];
	/* Cubic scale, like wpctl / pavucontrol / Waybar's wireplumber module. */
	int pct = (int)lroundf(cbrtf(max) * 100.0f);
	p->cb(p->data, 1, pct, p->muted);
}

/* ------------------------------------------------------------------ sink node */

static void node_param(void *data, int seq, uint32_t id, uint32_t index, uint32_t next,
		       const struct spa_pod *param)
{
	struct bar_pw *p = data;
	(void)seq; (void)index; (void)next;
	DBG("param id=%u\n", id);
	if (id != SPA_PARAM_Props || param == NULL || !spa_pod_is_object(param))
		return;
	const struct spa_pod_object *obj = (const struct spa_pod_object *)param;
	const struct spa_pod_prop *prop;
	int changed = 0;
	SPA_POD_OBJECT_FOREACH(obj, prop) {
		switch (prop->key) {
		case SPA_PROP_channelVolumes: {
			float vols[MAX_CH];
			uint32_t n = spa_pod_copy_array(&prop->value, SPA_TYPE_Float, vols, MAX_CH);
			if (n > 0) {
				memcpy(p->volumes, vols, n * sizeof(float));
				p->n_ch = n;
				changed = 1;
			}
			break;
		}
		case SPA_PROP_mute: {
			bool m;
			if (spa_pod_get_bool(&prop->value, &m) == 0) {
				p->muted = m;
				changed = 1;
			}
			break;
		}
		default:
			break;
		}
	}
	if (changed) {
		p->have_props = 1;
		p->ready = 1;
		notify(p);
	}
}

static const struct pw_node_events node_events = {
	PW_VERSION_NODE_EVENTS,
	.param = node_param,
};

static void unbind_sink(struct bar_pw *p)
{
	if (p->sink) {
		spa_hook_remove(&p->sink_listener);
		pw_proxy_destroy((struct pw_proxy *)p->sink);
		p->sink = NULL;
	}
	p->sink_id = SPA_ID_INVALID;
	p->have_props = 0;
	p->n_ch = 0;
}

static void rebind_sink(struct bar_pw *p)
{
	uint32_t id = SPA_ID_INVALID;
	for (int i = 0; i < p->n_nodes; i++)
		if (strcmp(p->nodes[i].name, p->default_sink) == 0)
			id = p->nodes[i].id;
	if (id == p->sink_id)
		return;
	unbind_sink(p);
	if (id == SPA_ID_INVALID) {
		notify(p);
		return;
	}
	p->sink = pw_registry_bind(p->registry, id, PW_TYPE_INTERFACE_Node, PW_VERSION_NODE, 0);
	if (!p->sink)
		return;
	p->sink_id = id;
	pw_node_add_listener(p->sink, &p->sink_listener, &node_events, p);
	uint32_t ids[] = { SPA_PARAM_Props };
	pw_node_subscribe_params(p->sink, ids, 1);
}

/* ------------------------------------------------------------------ metadata */

static int metadata_property(void *data, uint32_t subject, const char *key, const char *type,
			     const char *value)
{
	struct bar_pw *p = data;
	(void)subject; (void)type;
	if (key == NULL) {
		/* All properties cleared. */
		p->default_sink[0] = 0;
		rebind_sink(p);
		return 0;
	}
	DBG("metadata %s = %s\n", key, value ? value : "(null)");
	if (strcmp(key, "default.audio.sink") != 0)
		return 0;
	p->default_sink[0] = 0;
	if (value) {
		/* value is JSON: {"name":"alsa_output..."} */
		struct spa_json it[2];
		char k[64];
		spa_json_init(&it[0], value, strlen(value));
		if (spa_json_enter_object(&it[0], &it[1]) > 0) {
			while (spa_json_get_string(&it[1], k, sizeof(k)) > 0) {
				if (strcmp(k, "name") == 0) {
					spa_json_get_string(&it[1], p->default_sink, sizeof(p->default_sink));
					break;
				}
				if (spa_json_next(&it[1], &value) <= 0)
					break;
			}
		}
	}
	rebind_sink(p);
	return 0;
}

static const struct pw_metadata_events metadata_events = {
	PW_VERSION_METADATA_EVENTS,
	.property = metadata_property,
};

/* ------------------------------------------------------------------ registry */

static void registry_global(void *data, uint32_t id, uint32_t permissions, const char *type,
			    uint32_t version, const struct spa_dict *props)
{
	struct bar_pw *p = data;
	(void)permissions; (void)version;
	DBG("global %u %s\n", id, type);
	if (strcmp(type, PW_TYPE_INTERFACE_Node) == 0 && props) {
		const char *cls = spa_dict_lookup(props, PW_KEY_MEDIA_CLASS);
		const char *name = spa_dict_lookup(props, PW_KEY_NODE_NAME);
		/* The default sink can be Audio/Sink, Audio/Duplex (virtual devices), ...:
		 * keep every audio node and match it by name against the metadata. */
		if (!cls || !name || strncmp(cls, "Audio/", 6) != 0 || p->n_nodes == MAX_NODES)
			return;
		struct node_entry *e = &p->nodes[p->n_nodes++];
		e->id = id;
		snprintf(e->name, sizeof(e->name), "%s", name);
		rebind_sink(p);
	} else if (strcmp(type, PW_TYPE_INTERFACE_Metadata) == 0 && props && !p->metadata) {
		const char *name = spa_dict_lookup(props, PW_KEY_METADATA_NAME);
		if (!name || strcmp(name, "default") != 0)
			return;
		p->metadata = pw_registry_bind(p->registry, id, PW_TYPE_INTERFACE_Metadata,
					       PW_VERSION_METADATA, 0);
		if (!p->metadata)
			return;
		p->metadata_id = id;
		pw_metadata_add_listener(p->metadata, &p->metadata_listener, &metadata_events, p);
	}
}

static void registry_global_remove(void *data, uint32_t id)
{
	struct bar_pw *p = data;
	for (int i = 0; i < p->n_nodes; i++) {
		if (p->nodes[i].id == id) {
			p->nodes[i] = p->nodes[--p->n_nodes];
			break;
		}
	}
	if (id == p->sink_id) {
		unbind_sink(p);
		notify(p);
	}
	if (p->metadata && id == p->metadata_id) {
		spa_hook_remove(&p->metadata_listener);
		pw_proxy_destroy((struct pw_proxy *)p->metadata);
		p->metadata = NULL;
	}
}

static const struct pw_registry_events registry_events = {
	PW_VERSION_REGISTRY_EVENTS,
	.global = registry_global,
	.global_remove = registry_global_remove,
};

static void core_error(void *data, uint32_t id, int seq, int res, const char *message)
{
	struct bar_pw *p = data;
	(void)seq;
	DBG("core error id=%u res=%d %s\n", id, res, message ? message : "");
	if (id == PW_ID_CORE && res == -EPIPE) {
		/* The PipeWire daemon went away. */
		p->failed = 1;
		unbind_sink(p);
		notify(p);
	}
}

static void core_done(void *data, uint32_t id, int seq)
{
	struct bar_pw *p = data;
	if (id != PW_ID_CORE || seq != p->sync_seq)
		return;
	/* Phase 1: registry dumped (metadata bound). Phase 2: metadata properties
	 * delivered (sink bound). Phase 3: the sink's params delivered. */
	if (++p->sync_phase < 3 && !p->ready)
		p->sync_seq = pw_core_sync(p->core, PW_ID_CORE, p->sync_seq);
	else
		p->ready = 1;
}

static const struct pw_core_events core_events = {
	PW_VERSION_CORE_EVENTS,
	.done = core_done,
	.error = core_error,
};

/* ------------------------------------------------------------------ public API */

struct bar_pw *bar_pw_new(bar_pw_cb cb, void *data)
{
	pw_init(NULL, NULL);
	struct bar_pw *p = calloc(1, sizeof(*p));
	if (!p)
		return NULL;
	p->cb = cb;
	p->data = data;
	p->sink_id = SPA_ID_INVALID;
	p->metadata_id = SPA_ID_INVALID;

	p->loop = pw_loop_new(NULL);
	if (!p->loop)
		goto fail;
	/* Stock client.conf, minus everything a volume control does not need: no
	 * realtime module (RTKit over D-Bus), no client-node/device/adapter, no
	 * session-manager interfaces. Only protocol-native and metadata remain. */
	struct pw_properties *props = pw_properties_new(
		"module.rt", "false",
		"module.client-node", "false",
		"module.client-device", "false",
		"module.adapter", "false",
		"module.session-manager", "false",
		"context.num-data-loops", "0",
		NULL);
	p->context = pw_context_new(p->loop, props, 0);
	if (!p->context)
		goto fail;
	p->core = pw_context_connect(p->context, NULL, 0);
	if (!p->core)
		goto fail;
	pw_core_add_listener(p->core, &p->core_listener, &core_events, p);
	p->registry = pw_core_get_registry(p->core, PW_VERSION_REGISTRY, 0);
	pw_registry_add_listener(p->registry, &p->registry_listener, &registry_events, p);
	p->sync_seq = pw_core_sync(p->core, PW_ID_CORE, 0);
	pw_loop_enter(p->loop);
	return p;
fail:
	bar_pw_destroy(p);
	return NULL;
}

int bar_pw_fd(struct bar_pw *p)
{
	return pw_loop_get_fd(p->loop);
}

int bar_pw_ready(struct bar_pw *p)
{
	return p->ready || p->failed;
}

int bar_pw_dispatch(struct bar_pw *p)
{
	pw_loop_iterate(p->loop, 0);
	return p->failed ? -1 : 0;
}

static void set_props(struct bar_pw *p, const float *vols, uint32_t n, int mute)
{
	if (!p->sink)
		return;
	uint8_t buf[1024];
	struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buf, sizeof(buf));
	struct spa_pod_frame f;
	spa_pod_builder_push_object(&b, &f, SPA_TYPE_OBJECT_Props, SPA_PARAM_Props);
	if (vols && n > 0) {
		spa_pod_builder_prop(&b, SPA_PROP_channelVolumes, 0);
		spa_pod_builder_array(&b, sizeof(float), SPA_TYPE_Float, n, vols);
	}
	if (mute >= 0) {
		spa_pod_builder_prop(&b, SPA_PROP_mute, 0);
		spa_pod_builder_bool(&b, mute != 0);
	}
	struct spa_pod *pod = spa_pod_builder_pop(&b, &f);
	pw_node_set_param(p->sink, SPA_PARAM_Props, 0, pod);
}

void bar_pw_set_volume(struct bar_pw *p, int pct)
{
	if (!p->sink || p->n_ch == 0)
		return;
	if (pct < 0)
		pct = 0;
	float lin = (float)pct / 100.0f;
	float cubic = lin * lin * lin;
	float vols[MAX_CH];
	for (uint32_t i = 0; i < p->n_ch; i++)
		vols[i] = cubic;
	set_props(p, vols, p->n_ch, -1);
}

void bar_pw_set_mute(struct bar_pw *p, int mute)
{
	set_props(p, NULL, 0, mute);
}

void bar_pw_destroy(struct bar_pw *p)
{
	if (!p)
		return;
	unbind_sink(p);
	if (p->metadata) {
		spa_hook_remove(&p->metadata_listener);
		pw_proxy_destroy((struct pw_proxy *)p->metadata);
	}
	if (p->registry) {
		spa_hook_remove(&p->registry_listener);
		pw_proxy_destroy((struct pw_proxy *)p->registry);
	}
	if (p->core) {
		spa_hook_remove(&p->core_listener);
		pw_core_disconnect(p->core);
	}
	if (p->context)
		pw_context_destroy(p->context);
	if (p->loop) {
		pw_loop_leave(p->loop);
		pw_loop_destroy(p->loop);
	}
	free(p);
}
