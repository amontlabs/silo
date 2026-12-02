/*
 * silo_client.h: the C interface of Silo's engine client, protocol v2.
 *
 * The app links libsilo_client and calls these functions; the engine runs as its own program
 * and the client speaks to it on its Unix socket.
 *
 * Rules every caller keeps:
 *
 * - Call silo_client_init once before anything else, and silo_client_deinit once at the end.
 * - Every function returns a SiloStatus. code is SILO_OK on success; otherwise it names the
 *   failure, and message holds a short text the caller frees with silo_buf_free. The status of
 *   one call never changes the status of another: there is no global error.
 * - A SiloClient is a handle: an id the library checks on every call. A handle it never issued
 *   is refused with SILO_INVALID_HANDLE, one already closed with SILO_HANDLE_CLOSED.
 * - Text passed in is a SiloStr: borrowed, read during the call only, not ended by a zero byte.
 * - Every SiloBuf the library fills is owned by the caller and freed with silo_buf_free, once.
 *   Freeing sets it to { NULL, 0 }; a buffer the library did not issue, or one freed already, is
 *   refused with SILO_INVALID_BUFFER.
 * - Ids are never 0: 0 in an id field of an output means "absent".
 * - One handle may be used from several threads. Calls on it are carried out one at a time,
 *   except silo_engine_follow, which runs beside the other calls on its own connection and
 *   never holds up silo_engine_snapshot while it waits.
 * - silo_client_close and silo_client_deinit may be called while another thread is in a call:
 *   that call is woken and returns a failure, and the handle is freed when it has returned.
 *   A call still waiting for its turn on the handle returns SILO_HANDLE_CLOSED without reaching
 *   the engine. silo_client_deinit returns once every such call has. A call it woke returns its
 *   failure with no message: the library frees every buffer it holds as it stops. A handle is
 *   never issued twice, even across silo_client_deinit and silo_client_init.
 * - A handle's calls and reads are pinned to the history of the engine it opened on. Once the
 *   engine is rebuilt with a new history, none of them is carried out or answered in it: a call
 *   already written to the engine fails with SILO_OUTCOME_UNKNOWN, and every other call and
 *   read, then and after, with SILO_HISTORY_CHANGED. silo_engine_follow and silo_engine_snapshot
 *   are not pinned: they follow the engine into the new history, and the follow says
 *   SILO_FOLLOW_RESYNC with it, so the caller sees the rebuild. The handle stays open until the
 *   caller closes it with silo_client_close; a new handle works in the new history.
 * - A call is sent again, with the same number, when the connection drops before its reply, and
 *   once more in a new session when the engine had evicted its session before reading it. It
 *   fails with SILO_OUTCOME_UNKNOWN when it may or may not have been carried out: the connection
 *   dropped every time, or the engine, when the call was sent again after a drop, had evicted
 *   its session or taken a later number of it, or what then answered at its socket was another
 *   version, another user or broke the protocol. The next call then goes in a new session.
 * - Answers are UTF-8 JSON objects whose first field is "v", the version of their form. A list
 *   is {"v":2,"rows":[...]}, every page of it: the library pages through the engine's answer.
 *   silo_record_query answers with the stored record lines, one per line, each with its "v":
 *   the version of the record, 1, which records keep so that old ones stay readable.
 */

#ifndef SILO_CLIENT_H
#define SILO_CLIENT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define SILO_PROTOCOL_VERSION 2

/* Named failures. 1 to 34 are the engine's own, with the numbers of protocol v2. 13 and 18 name
   nothing, so no number ever names two failures. */
typedef enum SiloErrorCode {
    SILO_OK = 0,
    SILO_ENGINE_UNREACHABLE = 1,
    SILO_VERSION_UNSUPPORTED = 2,
    SILO_UNAUTHENTICATED = 3,
    SILO_INVALID_INPUT = 4,
    SILO_SESSION_EVICTED = 5,
    SILO_NUMBER_TOO_LOW = 6,
    SILO_CONTENT_DIFFERS = 7,
    SILO_SOURCE_FULL = 8,
    SILO_TABLE_FULL = 9,
    SILO_RECORD_BEHIND = 10,
    SILO_OUTCOME_UNKNOWN = 11,
    SILO_NOT_ALLOWED = 12,
    SILO_DISK_TOO_SMALL = 14,
    SILO_UNKNOWN_COMPUTER = 15,
    SILO_INVALID_STATE = 16,
    SILO_OPERATION_UNDER_WAY = 17,
    SILO_COMPUTER_RUNNING = 19,
    SILO_INVALID_HOST = 20,
    SILO_DUPLICATE_SECRET_NAME = 21,
    SILO_EMPTY_HOSTS = 22,
    SILO_UNKNOWN_SECRET = 23,
    SILO_UNKNOWN_CHECKPOINT = 24,
    SILO_UNKNOWN_LINK = 25,
    SILO_PORT_BUSY = 26,
    SILO_EXPIRED = 27,
    SILO_UNKNOWN_PORT = 28,
    SILO_NOT_SUPPORTED_IN_MVP = 29,
    SILO_UNKNOWN_RECEIPT = 30,
    SILO_WRITE_FAILED = 31,
    SILO_STATE_DAMAGED = 32,
    SILO_LOG_DAMAGED = 33,
    SILO_DRIVER_FAILED = 34,

    /* The client's own. */
    SILO_INVALID_HANDLE = 1001,
    SILO_HANDLE_CLOSED = 1002,
    SILO_INVALID_ARGUMENT = 1003,
    SILO_OUT_OF_MEMORY = 1004,
    SILO_NOT_INITIALIZED = 1005,
    SILO_ALREADY_INITIALIZED = 1006,
    /* silo_client_deinit found handles or buffers still open; it closed and freed them. */
    SILO_LEFT_OPEN = 1007,
    SILO_PROTOCOL_VIOLATION = 1008,
    SILO_INVALID_BUFFER = 1009,
    SILO_SOCKET_PATH_TOO_LONG = 1010,
    /* The engine was rebuilt with another history than the one the handle opened on: the
       caller closes the handle and opens a new one. */
    SILO_HISTORY_CHANGED = 1011
} SiloErrorCode;

/* Borrowed text: read during the call only. */
typedef struct SiloStr {
    const char *ptr;
    size_t len;
} SiloStr;

/* Owned bytes: the caller frees them with silo_buf_free. */
typedef struct SiloBuf {
    uint8_t *ptr;
    size_t len;
} SiloBuf;

typedef struct SiloStatus {
    int32_t code; /* a SiloErrorCode */
    SiloBuf message;
} SiloStatus;

typedef uint64_t SiloClient;

typedef enum SiloNetworkMode {
    SILO_NETWORK_OPEN = 1,
    SILO_NETWORK_LIMITED = 2,
    SILO_NETWORK_CLOSED = 3
} SiloNetworkMode;

typedef enum SiloPortKind {
    SILO_PORT_ONESHOT_CALLBACK = 1,
    SILO_PORT_FORWARD = 2
} SiloPortKind;

typedef enum SiloExportFormat {
    SILO_EXPORT_MARKDOWN = 1,
    SILO_EXPORT_JSONL = 2,
    SILO_EXPORT_BUNDLE = 3
} SiloExportFormat;

/* What an accepted mutating call returns. A field the call does not fill is 0. */
typedef struct SiloAccepted {
    uint64_t op;
    uint64_t computer;
    uint64_t secret;
    uint64_t checkpoint;
    uint64_t link;
    uint64_t port;
    uint16_t host_port;
    /* For silo_secrets_add and silo_secrets_attach: what the engine holds of the secret (its
     * name, its hosts, the placeholder a computer sees), as {"v":2,...}. Owned by the caller,
     * who frees it with silo_buf_free. {NULL, 0} for every other call. */
    SiloBuf details_json;
} SiloAccepted;

/* An optional number: present is false when there is none. */
typedef struct SiloOptI64 {
    bool present;
    int64_t value;
} SiloOptI64;

typedef struct SiloOptU32 {
    bool present;
    uint32_t value;
} SiloOptU32;

typedef struct SiloOptU64 {
    bool present;
    uint64_t value;
} SiloOptU64;

/* Which record lines a query returns. */
typedef enum SiloRecordIs {
    SILO_RECORD_ALL = 1,
    SILO_RECORD_FACT = 2,
    SILO_RECORD_REPORT = 3
} SiloRecordIs;

/* Bits of the kinds of record lines, for silo_record_query's kinds. */
#define SILO_RECORD_KIND_MODEL_CALL (1ull << 0)
#define SILO_RECORD_KIND_TOOL_CALL (1ull << 1)
#define SILO_RECORD_KIND_FILE_CHANGE (1ull << 2)
#define SILO_RECORD_KIND_HOST_REACHED (1ull << 3)
#define SILO_RECORD_KIND_CONTROL (1ull << 4)
#define SILO_RECORD_KIND_GAP (1ull << 5)
#define SILO_RECORD_KIND_REPORT (1ull << 6)

typedef enum SiloFollowKind {
    /* Nothing new before the time ran out. */
    SILO_FOLLOW_NONE = 0,
    /* Whole inputs' events were applied; events_json lists them. */
    SILO_FOLLOW_EVENTS = 1,
    /* The client started again from the whole state; read it with silo_engine_snapshot. */
    SILO_FOLLOW_RESYNC = 2
} SiloFollowKind;

typedef struct SiloFollow {
    int32_t kind; /* a SiloFollowKind */
    /* The history and the event number the client's state is now at. */
    uint64_t history_hi;
    uint64_t history_lo;
    uint64_t seq;
    uint32_t events;
    SiloBuf events_json;
} SiloFollow;

/* Start and stop. */
SiloStatus silo_client_init(void);
SiloStatus silo_client_deinit(void);
/* Frees a buffer the library filled, and sets it to { NULL, 0 }. */
SiloStatus silo_buf_free(SiloBuf *buf);

/* Connects to the engine whose data directory is data_dir, and opens a session. */
SiloStatus silo_client_open(SiloStr data_dir, SiloClient *out);
SiloStatus silo_client_close(SiloClient client);

/* engine */
SiloStatus silo_engine_status(SiloClient client, SiloBuf *out_json);
/* The whole state the client holds, as {"v":2,"history":...,"seq":...,...}. silo_engine_follow
 * then hands out every event after it, in order, or SILO_FOLLOW_RESYNC. */
SiloStatus silo_engine_snapshot(SiloClient client, SiloBuf *out_json);
/* Waits up to timeout_ms (-1: no limit; below -1: SILO_INVALID_ARGUMENT) for the engine's next
 * events, and applies them. events_json is {"v":2,"events":[...]}. SILO_FOLLOW_RESYNC means the
 * client's state is not the one last handed out (the first follow before any snapshot, a rebuilt
 * engine, events that could not be handed out): read it again with silo_engine_snapshot. */
SiloStatus silo_engine_follow(SiloClient client, int32_t timeout_ms, SiloFollow *out);

/* computers */
SiloStatus silo_computers_setup(SiloClient client, SiloStr name, int32_t network_mode, SiloAccepted *out);
SiloStatus silo_computers_list(SiloClient client, SiloBuf *out_json);
SiloStatus silo_computers_get(SiloClient client, uint64_t computer, SiloBuf *out_json);
SiloStatus silo_computers_start(SiloClient client, uint64_t computer, SiloAccepted *out);
SiloStatus silo_computers_stop(SiloClient client, uint64_t computer, SiloAccepted *out);
SiloStatus silo_computers_pause(SiloClient client, uint64_t computer, SiloAccepted *out);
SiloStatus silo_computers_resume(SiloClient client, uint64_t computer, SiloAccepted *out);
SiloStatus silo_computers_drop(SiloClient client, uint64_t computer, SiloAccepted *out);
SiloStatus silo_computers_ssh_info(SiloClient client, uint64_t computer, SiloBuf *out_json);

/* network */
SiloStatus silo_network_set_mode(SiloClient client, uint64_t computer, int32_t mode, SiloAccepted *out);
SiloStatus silo_network_allow_host(SiloClient client, uint64_t computer, SiloStr host, SiloAccepted *out);
SiloStatus silo_network_revoke_host(SiloClient client, uint64_t computer, SiloStr host, SiloAccepted *out);
SiloStatus silo_network_list_hosts(SiloClient client, uint64_t computer, SiloBuf *out_json);

/* secrets. silo_secrets_add wipes value_len bytes at value before it returns, whatever the
 * outcome: the caller's copy of the secret is gone once the call is made. */
SiloStatus silo_secrets_add(SiloClient client, SiloStr name, const SiloStr *allowed_hosts, size_t allowed_hosts_len,
                            uint8_t *value, size_t value_len, SiloAccepted *out);
SiloStatus silo_secrets_list(SiloClient client, SiloBuf *out_json);
SiloStatus silo_secrets_attach(SiloClient client, uint64_t secret, uint64_t computer, SiloStr env_var, SiloAccepted *out);
SiloStatus silo_secrets_detach(SiloClient client, uint64_t secret, uint64_t computer, SiloAccepted *out);
SiloStatus silo_secrets_delete(SiloClient client, uint64_t secret, SiloAccepted *out);

/* checkpoints. A label of length 0 with a NULL ptr is no label. */
SiloStatus silo_checkpoints_create(SiloClient client, uint64_t computer, SiloStr label, SiloAccepted *out);
SiloStatus silo_checkpoints_list(SiloClient client, uint64_t computer, SiloBuf *out_json);
SiloStatus silo_checkpoints_restore(SiloClient client, uint64_t computer, uint64_t checkpoint, SiloAccepted *out);
SiloStatus silo_checkpoints_fork(SiloClient client, uint64_t computer, uint64_t checkpoint, SiloStr name, SiloAccepted *out);
SiloStatus silo_checkpoints_diff(SiloClient client, uint64_t computer, uint64_t from, uint64_t to, SiloBuf *out_json);

/* links */
SiloStatus silo_links_list_pending(SiloClient client, SiloBuf *out_json);
SiloStatus silo_links_approve(SiloClient client, uint64_t link, SiloAccepted *out);
SiloStatus silo_links_deny(SiloClient client, uint64_t link, SiloAccepted *out);

/* ports. computer 0 lists the ports of every computer. */
SiloStatus silo_ports_list(SiloClient client, uint64_t computer, SiloBuf *out_json);
SiloStatus silo_ports_open(SiloClient client, uint64_t computer, uint16_t guest_port, int32_t kind, SiloAccepted *out);
SiloStatus silo_ports_close(SiloClient client, uint64_t port, SiloAccepted *out);

/* record. computer 0 reads the engine's own record, which holds every event. */
/* Every matching line, page after page, as stored, one per line. kinds not present is every
 * kind; is is a SiloRecordIs; a limit of 0 is no line. after_seq present is only the lines whose
 * seq is past it: a reader that holds the lines up to one seq reads the rest with it, whatever
 * the times of the lines, since the wall clock can step back while seq never does. */
SiloStatus silo_record_query(SiloClient client, uint64_t computer, SiloOptI64 since_ns, SiloOptI64 until_ns, SiloOptU64 kinds,
                             int32_t is, SiloOptU32 limit, SiloOptU64 after_seq, SiloBuf *out_jsonl);
/* silo_record_query, page by page: on_page gets the lines of each page that holds any, as
 * stored, one per line, each ending in a newline, as the engine answers them, so the caller holds
 * one page at a time and never the whole record. (lines, len) is the library's, and only for the
 * call: copy what is kept. on_page runs while the call holds the handle and must not call the
 * library with the same client. A failure after some pages returns its status: the pages handed
 * out before it belong to no whole answer, and the caller drops them. on_page NULL is
 * SILO_INVALID_ARGUMENT, and no page is read. */
typedef void (*SiloRecordPageFn)(const char *lines, size_t len, void *ctx);
SiloStatus silo_record_query_pages(SiloClient client, uint64_t computer, SiloOptI64 since_ns, SiloOptI64 until_ns,
                                   SiloOptU64 kinds, int32_t is, SiloOptU32 limit, SiloOptU64 after_seq,
                                   SiloRecordPageFn on_page, void *ctx);
SiloStatus silo_record_head(SiloClient client, uint64_t computer, SiloBuf *out_json);
SiloStatus silo_record_verify(SiloClient client, uint64_t computer, SiloBuf *out_json);

/* receipts. A receipt is named by the checkpoint that ends it.
 *
 * silo_receipts_get_between and silo_receipts_export_between: the span from checkpoint from to
 * checkpoint to, taken of computer. from is taken of computer before to, or of a computer that
 * computer descends from by forks, at any depth, at or before the checkpoint the fork on the way
 * down was made from; that computer may have been dropped since. Any other from, such as one of
 * a sibling or one taken of an ancestor after the fork, is refused with SILO_UNKNOWN_CHECKPOINT.
 *
 * silo_receipts_export and silo_receipts_export_between: with an empty dest_path, out holds the
 * exported Markdown or JSON lines. With dest_path, the engine writes the export there and out is
 * {"v":2,"kind":"written","data":"<dest_path>"}: a file for Markdown and JSON lines, a directory
 * for a bundle, which needs dest_path and holds receipt.md, record.jsonl with include_record, and
 * diffs.json ({"v":2,"diffs":[...]}) with include_diffs. A bundle is made beside dest_path and
 * put in place in one step. A directory already at dest_path is replaced only when it is empty
 * or holds an earlier bundle: receipt.md, perhaps record.jsonl and diffs.json, each a regular
 * file, and nothing else. Any other directory is left as it is and the call is refused with
 * SILO_NOT_ALLOWED. dest_path is absolute, passes through no symbolic link, names no "." or
 * "..", and is not inside the engine's data directory. An export written to a file is not sent
 * again after the connection drops: the call fails with SILO_OUTCOME_UNKNOWN. */
SiloStatus silo_receipts_list(SiloClient client, uint64_t computer, SiloOptI64 since_ns, SiloOptI64 until_ns, SiloBuf *out_json);
SiloStatus silo_receipts_get(SiloClient client, uint64_t receipt, SiloBuf *out_json);
SiloStatus silo_receipts_get_between(SiloClient client, uint64_t computer, uint64_t from, uint64_t to, SiloBuf *out_json);
SiloStatus silo_receipts_export(SiloClient client, uint64_t receipt, int32_t format, bool include_record, bool include_diffs,
                                SiloStr dest_path, SiloBuf *out);
SiloStatus silo_receipts_export_between(SiloClient client, uint64_t computer, uint64_t from, uint64_t to, int32_t format,
                                        bool include_record, bool include_diffs, SiloStr dest_path, SiloBuf *out);

#ifdef __cplusplus
}
#endif

#endif /* SILO_CLIENT_H */
