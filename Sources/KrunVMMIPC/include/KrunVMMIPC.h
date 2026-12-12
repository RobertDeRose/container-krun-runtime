#ifndef KRUN_VMM_IPC_H
#define KRUN_VMM_IPC_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Descriptors passed as inputs remain owned by the caller. Close each descriptor
// received on success. Calls return zero or negative errno unless noted below.

// Creates a connected pair of control sockets in fds.
int32_t krun_vmm_ipc_socketpair(int32_t fds[2]);

// Creates a listener. The caller removes the socket path after closing it.
int32_t krun_vmm_ipc_listen(const char *path, int32_t *listen_fd);

// Accepts a peer matching peer_uid or returns -ETIMEDOUT on poll timeout.
int32_t krun_vmm_ipc_accept(int32_t listen_fd, int32_t timeout_ms, uint32_t peer_uid, int32_t *fd);

// Opens the helper end of a named control connection.
int32_t krun_vmm_ipc_connect(const char *path, int32_t *fd);

// Sends a fixed-size opcode and guest port in network byte order.
int32_t krun_vmm_ipc_send_request(int32_t fd, uint32_t opcode, uint32_t port);

// Returns 1 for a request, 0 for clean EOF, or negative errno on failure.
int32_t krun_vmm_ipc_recv_request(int32_t fd, uint32_t *opcode, uint32_t *port);

// Sends a status and, on success, a copy of passed_fd. Use -1 on failure.
int32_t krun_vmm_ipc_send_response(int32_t fd, int32_t status, int32_t passed_fd);

// Receives the peer status and an owned descriptor on successful dial.
int32_t krun_vmm_ipc_recv_response(int32_t fd, int32_t *status, int32_t *passed_fd);

#ifdef __cplusplus
}
#endif

#endif
