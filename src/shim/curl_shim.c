#define _POSIX_C_SOURCE 200809L

#include <curl/curl.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>

typedef struct {
    char *data;
    size_t len;
    size_t cap;
    size_t max_bytes;
    int overflow;
} ZapBuf;

typedef struct {
    char etag[256];
    char last_modified[128];
    int64_t content_length;
} ZapHeaders;

static size_t write_buf_cb(void *ptr, size_t size, size_t nmemb, void *userdata) {
    if (size > 0 && nmemb > SIZE_MAX / size) {
        ((ZapBuf *)userdata)->overflow = 1;
        return 0;
    }
    size_t total = size * nmemb;
    ZapBuf *buf = (ZapBuf *)userdata;
    if (buf->max_bytes > 0 && (total > buf->max_bytes || buf->len > buf->max_bytes - total)) {
        buf->overflow = 1;
        return 0;
    }
    if (buf->len + total + 1 > buf->cap) {
        size_t new_cap = buf->cap == 0 ? 4096 : buf->cap * 2;
        while (new_cap < buf->len + total + 1) {
            if (new_cap > SIZE_MAX / 2) {
                new_cap = buf->len + total + 1;
                break;
            }
            new_cap *= 2;
        }
        char *next = realloc(buf->data, new_cap);
        if (!next) {
            return 0;
        }
        buf->data = next;
        buf->cap = new_cap;
    }
    memcpy(buf->data + buf->len, ptr, total);
    buf->len += total;
    buf->data[buf->len] = '\0';
    return total;
}

typedef struct {
    FILE *fp;
    size_t written;
    size_t max_bytes;
    int overflow;
} ZapFileSink;

static size_t write_file_cb(void *ptr, size_t size, size_t nmemb, void *userdata) {
    if (size > 0 && nmemb > SIZE_MAX / size) {
        ((ZapFileSink *)userdata)->overflow = 1;
        return 0;
    }
    size_t total = size * nmemb;
    ZapFileSink *sink = (ZapFileSink *)userdata;
    if (sink->max_bytes > 0 && (total > sink->max_bytes || sink->written > sink->max_bytes - total)) {
        sink->overflow = 1;
        return 0;
    }
    size_t w = fwrite(ptr, 1, total, sink->fp);
    sink->written += w;
    return w;
}

static void trim_crlf(char *s) {
    size_t n = strlen(s);
    while (n > 0 && (s[n - 1] == '\r' || s[n - 1] == '\n' || s[n - 1] == ' ' || s[n - 1] == '\t')) {
        s[--n] = '\0';
    }
}

static int has_crlf(const char *s) {
    if (!s) return 0;
    for (const char *p = s; *p; p++) {
        if (*p == '\r' || *p == '\n') return 1;
    }
    return 0;
}

static size_t header_cb(char *buffer, size_t size, size_t nitems, void *userdata) {
    size_t total = size * nitems;
    ZapHeaders *hdr = (ZapHeaders *)userdata;
    if (total > 5 && strncasecmp(buffer, "etag:", 5) == 0) {
        const char *val = buffer + 5;
        while (*val == ' ' || *val == '\t') val++;
        size_t avail = total - (size_t)(val - buffer);
        if (avail >= sizeof(hdr->etag)) avail = sizeof(hdr->etag) - 1;
        memcpy(hdr->etag, val, avail);
        hdr->etag[avail] = '\0';
        trim_crlf(hdr->etag);
    } else if (total > 14 && strncasecmp(buffer, "last-modified:", 14) == 0) {
        const char *val = buffer + 14;
        while (*val == ' ' || *val == '\t') val++;
        size_t avail = total - (size_t)(val - buffer);
        if (avail >= sizeof(hdr->last_modified)) avail = sizeof(hdr->last_modified) - 1;
        memcpy(hdr->last_modified, val, avail);
        hdr->last_modified[avail] = '\0';
        trim_crlf(hdr->last_modified);
    } else if (total > 15 && strncasecmp(buffer, "content-length:", 15) == 0) {
        const char *val = buffer + 15;
        while (*val == ' ' || *val == '\t') val++;
        hdr->content_length = strtoll(val, NULL, 10);
    }
    return total;
}

typedef struct {
    curl_off_t resume_offset;
    int last_pct;
} ZapProgress;

static int progress_cb(void *clientp, curl_off_t dltotal, curl_off_t dlnow,
                       curl_off_t ultotal, curl_off_t ulnow) {
    (void)ultotal;
    (void)ulnow;
    ZapProgress *p = (ZapProgress *)clientp;
    if (dltotal <= 0) return 0;
    curl_off_t total = dltotal + p->resume_offset;
    curl_off_t now = dlnow + p->resume_offset;
    int pct = (int)((now * 100) / total);
    if (pct > 100) pct = 100;
    if (pct != p->last_pct) {
        p->last_pct = pct;
        double now_mb = (double)now / (1024.0 * 1024.0);
        double total_mb = (double)total / (1024.0 * 1024.0);
        fprintf(stderr, "\r  [download] %3d%% (%.1f / %.1f MiB)", pct, now_mb, total_mb);
        fflush(stderr);
    }
    return 0;
}

static void apply_common(CURL *easy, const char *url, const char *user_agent,
                         long timeout_secs, struct curl_slist **headers,
                         const char *if_none_match, const char *if_modified_since,
                         const char *extra_header, int https_only) {
    curl_easy_setopt(easy, CURLOPT_URL, url);
    curl_easy_setopt(easy, CURLOPT_USERAGENT, user_agent ? user_agent : "zap/0.1.0");
    curl_easy_setopt(easy, CURLOPT_FOLLOWLOCATION, 1L);
    curl_easy_setopt(easy, CURLOPT_MAXREDIRS, 10L);
#ifdef CURLOPT_PROTOCOLS_STR
    const char *protos = https_only ? "https" : "http,https";
    curl_easy_setopt(easy, CURLOPT_PROTOCOLS_STR, protos);
    curl_easy_setopt(easy, CURLOPT_REDIR_PROTOCOLS_STR, protos);
#endif
    curl_easy_setopt(easy, CURLOPT_SSL_VERIFYPEER, 1L);
    curl_easy_setopt(easy, CURLOPT_SSL_VERIFYHOST, 2L);
    curl_easy_setopt(easy, CURLOPT_ACCEPT_ENCODING, "");
    curl_easy_setopt(easy, CURLOPT_HTTP_VERSION, CURL_HTTP_VERSION_2TLS);
    curl_easy_setopt(easy, CURLOPT_CONNECTTIMEOUT, 15L);
    curl_easy_setopt(easy, CURLOPT_NOSIGNAL, 1L);
    if (timeout_secs > 0) {
        curl_easy_setopt(easy, CURLOPT_TIMEOUT, timeout_secs);
    }
    if (if_none_match && if_none_match[0] != '\0' && !has_crlf(if_none_match)) {
        char h[320];
        snprintf(h, sizeof(h), "If-None-Match: %s", if_none_match);
        *headers = curl_slist_append(*headers, h);
    }
    if (if_modified_since && if_modified_since[0] != '\0' && !has_crlf(if_modified_since)) {
        char h[192];
        snprintf(h, sizeof(h), "If-Modified-Since: %s", if_modified_since);
        *headers = curl_slist_append(*headers, h);
    }
    if (extra_header && extra_header[0] != '\0' && !has_crlf(extra_header)) {
        *headers = curl_slist_append(*headers, extra_header);
    }
    if (*headers) {
        curl_easy_setopt(easy, CURLOPT_HTTPHEADER, *headers);
    }
}

static void copy_out_headers(const ZapHeaders *hdr, char *out_etag, size_t etag_cap,
                             char *out_last_mod, size_t last_mod_cap) {
    if (out_etag && etag_cap > 0) {
        size_t n = strlen(hdr->etag);
        if (n >= etag_cap) n = etag_cap - 1;
        memcpy(out_etag, hdr->etag, n);
        out_etag[n] = '\0';
    }
    if (out_last_mod && last_mod_cap > 0) {
        size_t n = strlen(hdr->last_modified);
        if (n >= last_mod_cap) n = last_mod_cap - 1;
        memcpy(out_last_mod, hdr->last_modified, n);
        out_last_mod[n] = '\0';
    }
}

int zap_curl_global_init(void) {
    return (int)curl_global_init(CURL_GLOBAL_DEFAULT);
}

void zap_curl_global_cleanup(void) {
    curl_global_cleanup();
}

void zap_curl_free(void *ptr) {
    free(ptr);
}

int zap_curl_get(const char *url,
                 const char *user_agent,
                 const char *if_none_match,
                 const char *if_modified_since,
                 const char *extra_header,
                 long timeout_secs,
                 size_t max_bytes,
                 int https_only,
                 char **out_data,
                 size_t *out_len,
                 long *out_status,
                 char *out_etag,
                 size_t etag_cap,
                 char *out_last_mod,
                 size_t last_mod_cap) {
    *out_data = NULL;
    *out_len = 0;
    *out_status = 0;

    CURL *easy = curl_easy_init();
    if (!easy) return -1;

    ZapBuf buf = {0};
    buf.max_bytes = max_bytes;
    ZapHeaders hdr = {0};
    struct curl_slist *headers = NULL;

    apply_common(easy, url, user_agent, timeout_secs, &headers,
                 if_none_match, if_modified_since, extra_header, https_only);
    curl_easy_setopt(easy, CURLOPT_WRITEFUNCTION, write_buf_cb);
    curl_easy_setopt(easy, CURLOPT_WRITEDATA, &buf);
    curl_easy_setopt(easy, CURLOPT_HEADERFUNCTION, header_cb);
    curl_easy_setopt(easy, CURLOPT_HEADERDATA, &hdr);

    CURLcode rc = curl_easy_perform(easy);
    long status = 0;
    curl_easy_getinfo(easy, CURLINFO_RESPONSE_CODE, &status);
    *out_status = status;
    copy_out_headers(&hdr, out_etag, etag_cap, out_last_mod, last_mod_cap);

    curl_slist_free_all(headers);
    curl_easy_cleanup(easy);

    if (rc != CURLE_OK) {
        free(buf.data);
        if (buf.overflow) return -2;
        if (rc == CURLE_OPERATION_TIMEDOUT) return -4;
        return (int)rc;
    }

    *out_data = buf.data;
    *out_len = buf.len;
    return 0;
}

int zap_curl_download(const char *url,
                      const char *dest_path,
                      const char *user_agent,
                      const char *if_none_match,
                      const char *if_modified_since,
                      const char *extra_header,
                      int64_t resume_from,
                      long timeout_secs,
                      size_t max_bytes,
                      int show_progress,
                      int https_only,
                      long *out_status,
                      char *out_etag,
                      size_t etag_cap,
                      char *out_last_mod,
                      size_t last_mod_cap) {
    *out_status = 0;

    int flags = O_WRONLY | O_CREAT | O_NOFOLLOW | (resume_from > 0 ? O_APPEND : O_TRUNC);
    int fd = open(dest_path, flags, 0644);
    if (fd < 0) return -3;
    FILE *fp = fdopen(fd, resume_from > 0 ? "ab" : "wb");
    if (!fp) {
        close(fd);
        return -3;
    }

    CURL *easy = curl_easy_init();
    if (!easy) {
        fclose(fp);
        if (resume_from <= 0) unlink(dest_path);
        return -1;
    }

    ZapFileSink sink = { .fp = fp, .written = 0, .max_bytes = max_bytes, .overflow = 0 };
    ZapHeaders hdr = {0};
    ZapProgress prog = { .resume_offset = resume_from > 0 ? resume_from : 0, .last_pct = -1 };
    struct curl_slist *headers = NULL;

    apply_common(easy, url, user_agent, timeout_secs, &headers,
                 if_none_match, if_modified_since, extra_header, https_only);
    curl_easy_setopt(easy, CURLOPT_WRITEFUNCTION, write_file_cb);
    curl_easy_setopt(easy, CURLOPT_WRITEDATA, &sink);
    curl_easy_setopt(easy, CURLOPT_HEADERFUNCTION, header_cb);
    curl_easy_setopt(easy, CURLOPT_HEADERDATA, &hdr);
    if (max_bytes > 0) {
        curl_easy_setopt(easy, CURLOPT_MAXFILESIZE_LARGE, (curl_off_t)max_bytes);
    }
    if (resume_from > 0) {
        curl_easy_setopt(easy, CURLOPT_RESUME_FROM_LARGE, (curl_off_t)resume_from);
    }
    int use_prog = show_progress && isatty(STDERR_FILENO);
    if (use_prog) {
        curl_easy_setopt(easy, CURLOPT_NOPROGRESS, 0L);
        curl_easy_setopt(easy, CURLOPT_XFERINFOFUNCTION, progress_cb);
        curl_easy_setopt(easy, CURLOPT_XFERINFODATA, &prog);
    }

    CURLcode rc = curl_easy_perform(easy);
    if (use_prog && prog.last_pct >= 0) {
        fprintf(stderr, "\n");
        fflush(stderr);
    }
    long status = 0;
    curl_easy_getinfo(easy, CURLINFO_RESPONSE_CODE, &status);
    *out_status = status;
    copy_out_headers(&hdr, out_etag, etag_cap, out_last_mod, last_mod_cap);

    curl_slist_free_all(headers);
    curl_easy_cleanup(easy);
    int close_rc = fclose(fp);
    if (rc != CURLE_OK || close_rc != 0) {
        if (resume_from <= 0) unlink(dest_path);
        if (sink.overflow || rc == CURLE_FILESIZE_EXCEEDED) return -2;
        return rc != CURLE_OK ? (int)rc : -3;
    }
    return 0;
}

int zap_curl_head(const char *url,
                  const char *user_agent,
                  const char *if_none_match,
                  const char *if_modified_since,
                  const char *extra_header,
                  long timeout_secs,
                  int https_only,
                  long *out_status,
                  char *out_etag,
                  size_t etag_cap,
                  char *out_last_mod,
                  size_t last_mod_cap,
                  int64_t *out_content_len) {
    *out_status = 0;
    if (out_content_len) *out_content_len = -1;

    CURL *easy = curl_easy_init();
    if (!easy) return -1;

    ZapHeaders hdr = { .content_length = -1 };
    struct curl_slist *headers = NULL;

    apply_common(easy, url, user_agent, timeout_secs, &headers,
                 if_none_match, if_modified_since, extra_header, https_only);
    curl_easy_setopt(easy, CURLOPT_NOBODY, 1L);
    curl_easy_setopt(easy, CURLOPT_HEADERFUNCTION, header_cb);
    curl_easy_setopt(easy, CURLOPT_HEADERDATA, &hdr);

    CURLcode rc = curl_easy_perform(easy);
    long status = 0;
    curl_easy_getinfo(easy, CURLINFO_RESPONSE_CODE, &status);
    *out_status = status;
    if (out_content_len) *out_content_len = hdr.content_length;
    copy_out_headers(&hdr, out_etag, etag_cap, out_last_mod, last_mod_cap);

    curl_slist_free_all(headers);
    curl_easy_cleanup(easy);
    return (rc == CURLE_OK) ? 0 : (int)rc;
}

int zap_curl_fetch_many(const char *const *urls,
                        size_t count,
                        size_t max_concurrency,
                        const char *user_agent,
                        long timeout_secs,
                        size_t max_bytes_each,
                        char **out_data,
                        size_t *out_len,
                        long *out_status,
                        int *out_rc) {
    if (count == 0) return 0;
    if (max_concurrency == 0) max_concurrency = 6;
    if (max_concurrency > count) max_concurrency = count;

    CURLM *multi = curl_multi_init();
    if (!multi) return -1;
    curl_multi_setopt(multi, CURLMOPT_PIPELINING, (long)CURLPIPE_MULTIPLEX);
    curl_multi_setopt(multi, CURLMOPT_MAX_TOTAL_CONNECTIONS, (long)max_concurrency);

    ZapBuf *bufs = calloc(count, sizeof(ZapBuf));
    CURL **handles = calloc(count, sizeof(CURL *));
    if (!bufs || !handles) {
        free(bufs);
        free(handles);
        curl_multi_cleanup(multi);
        return -1;
    }

    size_t next = 0;
    int active = 0;
    while (next < count && (size_t)active < max_concurrency) {
        CURL *e = curl_easy_init();
        if (!e) break;
        bufs[next].max_bytes = max_bytes_each;
        struct curl_slist *hdrs = NULL;
        apply_common(e, urls[next], user_agent, timeout_secs, &hdrs, NULL, NULL, NULL, 1);
        if (hdrs) curl_slist_free_all(hdrs);
        curl_easy_setopt(e, CURLOPT_WRITEFUNCTION, write_buf_cb);
        curl_easy_setopt(e, CURLOPT_WRITEDATA, &bufs[next]);
        curl_easy_setopt(e, CURLOPT_PRIVATE, (void *)(uintptr_t)next);
        curl_multi_add_handle(multi, e);
        handles[next] = e;
        next++;
        active++;
    }

    int running = 0;
    do {
        CURLMcode mc = curl_multi_perform(multi, &running);
        if (mc != CURLM_OK) break;

        CURLMsg *msg;
        int msgs_left = 0;
        while ((msg = curl_multi_info_read(multi, &msgs_left)) != NULL) {
            if (msg->msg == CURLMSG_DONE) {
                CURL *e = msg->easy_handle;
                void *priv = NULL;
                curl_easy_getinfo(e, CURLINFO_PRIVATE, &priv);
                size_t idx = (size_t)(uintptr_t)priv;
                long status = 0;
                curl_easy_getinfo(e, CURLINFO_RESPONSE_CODE, &status);
                out_status[idx] = status;
                out_rc[idx] = (int)msg->data.result;
                if (msg->data.result == CURLE_OK) {
                    out_data[idx] = bufs[idx].data;
                    out_len[idx] = bufs[idx].len;
                    bufs[idx].data = NULL;
                } else {
                    free(bufs[idx].data);
                    bufs[idx].data = NULL;
                    out_data[idx] = NULL;
                    out_len[idx] = 0;
                }
                curl_multi_remove_handle(multi, e);
                curl_easy_cleanup(e);
                handles[idx] = NULL;
                active--;

                if (next < count) {
                    CURL *ne = curl_easy_init();
                    if (ne) {
                        bufs[next].max_bytes = max_bytes_each;
                        struct curl_slist *hdrs = NULL;
                        apply_common(ne, urls[next], user_agent, timeout_secs, &hdrs, NULL, NULL, NULL, 1);
                        if (hdrs) curl_slist_free_all(hdrs);
                        curl_easy_setopt(ne, CURLOPT_WRITEFUNCTION, write_buf_cb);
                        curl_easy_setopt(ne, CURLOPT_WRITEDATA, &bufs[next]);
                        curl_easy_setopt(ne, CURLOPT_PRIVATE, (void *)(uintptr_t)next);
                        curl_multi_add_handle(multi, ne);
                        handles[next] = ne;
                        next++;
                        active++;
                        running++;
                    }
                }
            }
        }
        if (running > 0) {
            curl_multi_poll(multi, NULL, 0, 100, NULL);
        }
    } while (running > 0 || active > 0);

    for (size_t i = 0; i < count; i++) {
        if (handles[i]) {
            curl_multi_remove_handle(multi, handles[i]);
            curl_easy_cleanup(handles[i]);
        }
        free(bufs[i].data);
    }
    free(handles);
    free(bufs);
    curl_multi_cleanup(multi);
    return 0;
}
