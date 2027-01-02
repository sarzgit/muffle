#include <assert.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include "BloodMuffle.h"

extern _Thread_local volatile uint64_t __blood_heap_allocs, __blood_heap_bytes;
extern void *__blood_cell_alloc(uint64_t size, uint64_t alignment, const char *location);
extern void __blood_cell_free(void *ptr);

// Controlled allocator-failure hook for verifying OOM trap handling cleanly.
static _Thread_local volatile int fail_alloc = 0;

#define OOM_PROBE(ret_type, name, sig, args, fail_val) \
    __attribute__((visibility("hidden"))) ret_type probe_##name sig __asm__("_" #name); \
    ret_type probe_##name sig { \
        static ret_type (*real_fn) sig = NULL; \
        if (!real_fn) { real_fn = dlsym(RTLD_NEXT, #name); if (!real_fn) abort(); } \
        if (fail_alloc) return (fail_val); \
        return real_fn args; \
    }

OOM_PROBE(void *, malloc, (size_t n), (n), NULL)
OOM_PROBE(void *, calloc, (size_t n, size_t s), (n, s), NULL)
OOM_PROBE(void *, realloc, (void *p, size_t n), (p, n), NULL)
OOM_PROBE(void *, mmap, (void *p, size_t n, int prot, int flags, int fd, off_t off), (p, n, prot, flags, fd, off), MAP_FAILED)
#undef OOM_PROBE

#define GUARD_BYTE 0xA5u
#define LEAD_GUARD 16u
#define PAYLOAD_CAP 512u
#define TRAIL_GUARD 16u
#define BUF_TOTAL (LEAD_GUARD + PAYLOAD_CAP + TRAIL_GUARD)

#define ASSERT_NO_TRAP() do { \
    if (blood_last_trap_code() != 0) { \
        fprintf(stderr, "TRAP_DETECTED code=%d at %s:%d\n", blood_last_trap_code(), __FILE__, __LINE__); \
        blood_thread_leave(); \
        return 42; \
    } \
} while (0)

static void check_exact_guards(const uint8_t *buf, size_t written) {
    assert(written <= PAYLOAD_CAP);
    for (size_t i = 0; i < LEAD_GUARD; i++) {
        assert(buf[i] == GUARD_BYTE);
    }
    // Check EVERY byte immediately after `written` through the end of the buffer (zero blind spot).
    for (size_t i = LEAD_GUARD + written; i < BUF_TOTAL; i++) {
        assert(buf[i] == GUARD_BYTE);
    }
}

int main(int argc, char **argv) {
    assert(blood_thread_enter() == 0);
    if (argc == 2 && strcmp(argv[1], "--negative-zero-trap") == 0) {
        // Demonstrate a zero-returning trapped invocation fails ASSERT_NO_TRAP() IMMEDIATELY
        // BEFORE the next export (`muffle_cli_exit_code`) runs and clears `blood_last_trap_code()` (A9-S2-06).
        uint8_t zero_ret = muffle_wire_checksum(NULL, 4);
        assert(zero_ret == 0);
        ASSERT_NO_TRAP();
        fprintf(stderr, "UNEXPECTED_NEXT_EXPORT_REACHED\n");
        (void)muffle_cli_exit_code(0);
        blood_thread_leave();
        return 0;
    }
    assert(muffle_wire_version() == 1);
    ASSERT_NO_TRAP();

    // 1. Empty slice non-null sentinel test (distinct pointers, len 0)
    uint8_t in_sentinel = 0;
    uint8_t out_sentinel = 0;
    int32_t i32_sentinel = 0;
    assert(muffle_wire_checksum(&in_sentinel, 0) == 0);
    ASSERT_NO_TRAP();

    muffle_core_wire_ProfileSpec xm6 = {
        .built_in_id = 1,
        .noise_sub_type = 0x19,
        .eq_layout = 1,
        .battery_layout = 1,
        .battery_pair_sub = 0,
        .battery_case_sub = 0,
        .has_codec = 1,
        .has_dsee = 1,
        .has_speak_to_chat = 1,
        .preset_bits_0 = (1ULL << 0x00) | (1ULL << 0x20) | (1ULL << 0x30) | (1ULL << 0x31) | (1ULL << 0x32) | (1ULL << 0x33),
        .preset_bits_1 = 0,
        .preset_bits_2 = (1ULL << (0xA0 - 0x80)) | (1ULL << (0xA1 - 0x80)) | (1ULL << (0xA2 - 0x80)),
        .preset_bits_3 = 0,
    };

    // 2. Empty command rejected cleanly with WIRE_ERR_EMPTY_COMMAND (3)
    muffle_core_wire_WireResult r_empty = muffle_wire_validate(&in_sentinel, 0, &xm6);
    ASSERT_NO_TRAP();
    assert(r_empty.status == 3);

    // 3. Positive control + zero-allocation check on hot safety gate + encoder + static ACK + session step
    uint64_t pc_a0 = __blood_heap_allocs;
    uint64_t pc_b0 = __blood_heap_bytes;
    void *pc_cell = __blood_cell_alloc(43, 8, NULL);
    assert(pc_cell != NULL);
    __blood_cell_free(pc_cell);
    assert(__blood_heap_allocs - pc_a0 == 1);
    assert(__blood_heap_bytes - pc_b0 == 43);

    uint8_t guarded[BUF_TOTAL];
    uint8_t noise_cmd[9] = {0x68, 0x19, 0x01, 1, 1, 1, 15, 0, 0};
    const uint8_t hot_valid_cap[9] = {0x51, 0x04, 10, 13, 2, 0x00, 0, 0x30, 0};
    const uint8_t hot_caps[2] = {0x00, 0x30};
    const uint8_t hot_eq_set[4] = {0x58, 0x00, 0x30, 0x00};
    const uint8_t hot_framed_ack[9] = {0x3E, 0x01, 1, 0, 0, 0, 0, 2, 0x3C};
    uint8_t hot_stream_buf[64];
    int32_t hot_cap_triples[12];
    uint8_t hot_hs_query[4];

    uint64_t allocs_before = __blood_heap_allocs;
    uint64_t bytes_before = __blood_heap_bytes;
    for (int iter = 0; iter < 100; iter++) {
        memset(guarded, GUARD_BYTE, sizeof(guarded));
        muffle_core_wire_WireResult rv = muffle_wire_validate(noise_cmd, 9, &xm6);
        ASSERT_NO_TRAP();
        assert(rv.status == 0);

        muffle_core_wire_WireResult re = muffle_wire_encode_command(noise_cmd, 9, 0, 0x0C, &xm6, guarded + LEAD_GUARD, PAYLOAD_CAP);
        ASSERT_NO_TRAP();
        assert(re.status == 0 && re.written >= 18);
        check_exact_guards(guarded, re.written);

        memset(guarded, GUARD_BYTE, sizeof(guarded));
        muffle_core_wire_WireResult ra = muffle_wire_encode_ack(0x0C, 0, guarded + LEAD_GUARD, 9);
        ASSERT_NO_TRAP();
        assert(ra.status == 0 && ra.written == 9);
        check_exact_guards(guarded, ra.written);

        muffle_core_session_ReceiveStep rs = muffle_session_step_receive(
            0, 1, 0, 0, 1, 0, 1, 2, 0x01, 1, &in_sentinel, 0, 0, 0, 0, 0
        );
        ASSERT_NO_TRAP();
        assert(rs.action == 1 && rs.next_sequence == 1);

        // Zero-allocation verification for stream_advance, parse_eq_capability, plan_pump, step_handshake, cli_exit_code (A8-S2-07)
        muffle_core_wire_StreamStepState hss = muffle_wire_stream_advance(
            hot_framed_ack, 9, 0, 0, 0, 0, 0, 0, hot_stream_buf, sizeof(hot_stream_buf)
        );
        ASSERT_NO_TRAP();
        assert(hss.frame_ready == 1 && hss.data_type == 0x01 && hss.sequence == 1 && hss.bytes_consumed == 9);

        muffle_core_wire_EqCapabilityHeader hcap = muffle_wire_parse_eq_capability(hot_valid_cap, 9, 1, hot_cap_triples, 12);
        ASSERT_NO_TRAP();
        assert(hcap.status == 0 && hcap.preset_count == 2 && hcap.entries_written == 6);

        muffle_core_session_PumpDecision hpd = muffle_session_plan_pump(
            0, 0, 2, 1, 0, 0, 1, hot_eq_set, 4, &xm6, 1, 1, 1, 10, 13, hot_caps, 2, 10.0, 3.0
        );
        ASSERT_NO_TRAP();
        assert(hpd.action == 1 && hpd.deadline == 13.0);

        muffle_core_session_HandshakeStep hhs = muffle_session_step_handshake(0, 0, &in_sentinel, 0, hot_hs_query, sizeof(hot_hs_query));
        ASSERT_NO_TRAP();
        assert(hhs.action == 1 && hhs.next_stage == 1 && hhs.query_len == 2);

        int32_t h_ec0 = muffle_cli_exit_code(0);
        ASSERT_NO_TRAP();
        assert(h_ec0 == 0);
        int32_t h_ec4 = muffle_cli_exit_code(4);
        ASSERT_NO_TRAP();
        assert(h_ec4 == 2);
        int32_t h_ec3 = muffle_cli_exit_code(3);
        ASSERT_NO_TRAP();
        assert(h_ec3 == 1);
    }
    assert(__blood_heap_allocs == allocs_before);
    assert(__blood_heap_bytes == bytes_before);

    // 4. Forbidden opcodes rejected before any encoding
    const uint8_t forbidden[8] = {0xF8, 0x98, 0x24, 0x2D, 0xC4, 0x34, 0x38, 0x3E};
    for (size_t i = 0; i < 8; i++) {
        uint8_t cmd[2] = {forbidden[i], 0x00};
        muffle_core_wire_WireResult r = muffle_wire_encode_command(cmd, 2, 0, 0x0C, &xm6, &out_sentinel, 0);
        ASSERT_NO_TRAP();
        assert(r.status == 1 && r.detail == forbidden[i]);
    }

    // 5. Worst-case escaped-byte expansion + exact (required - 1) short-buffer non-mutation + exact guard
    const uint8_t reserved_body[6] = {0x3E, 0x3C, 0x3D, 0x3E, 0x3C, 0x3D};
    memset(guarded, GUARD_BYTE, sizeof(guarded));
    muffle_core_wire_WireResult r_probe = muffle_wire_frame_raw(0x0C, 0, reserved_body, 6, &out_sentinel, 0);
    ASSERT_NO_TRAP();
    assert(r_probe.status == 8 && r_probe.required >= 21);

    memset(guarded, GUARD_BYTE, sizeof(guarded));
    muffle_core_wire_WireResult r_short1 = muffle_wire_frame_raw(0x0C, 0, reserved_body, 6, guarded + LEAD_GUARD, r_probe.required - 1);
    ASSERT_NO_TRAP();
    assert(r_short1.status == 8 && r_short1.required == r_probe.required);
    check_exact_guards(guarded, 0);

    muffle_core_wire_WireResult r_fit = muffle_wire_frame_raw(0x0C, 0, reserved_body, 6, guarded + LEAD_GUARD, r_probe.required);
    ASSERT_NO_TRAP();
    assert(r_fit.status == 0 && r_fit.written == r_probe.required);
    assert(guarded[LEAD_GUARD] == 0x3E && guarded[LEAD_GUARD + r_fit.written - 1] == 0x3C);
    check_exact_guards(guarded, r_fit.written);

    // 6. Static ACK frame test with exact trailing guards
    memset(guarded, GUARD_BYTE, sizeof(guarded));
    muffle_core_wire_WireResult r_ack = muffle_wire_encode_ack(0x0C, 0, guarded + LEAD_GUARD, 9);
    ASSERT_NO_TRAP();
    assert(r_ack.status == 0 && r_ack.written == 9);
    const uint8_t expected_ack1[9] = {0x3E, 0x01, 1, 0, 0, 0, 0, 2, 0x3C};
    assert(memcmp(guarded + LEAD_GUARD, expected_ack1, 9) == 0);
    check_exact_guards(guarded, 9);

    // 7. Table 2 (0x0E) refused
    memset(guarded, GUARD_BYTE, sizeof(guarded));
    muffle_core_wire_WireResult r_t2 = muffle_wire_encode_command(noise_cmd, 9, 0, 0x0E, &xm6, guarded + LEAD_GUARD, 64);
    ASSERT_NO_TRAP();
    assert(r_t2.status == 5 && r_t2.detail == 0x0E);
    check_exact_guards(guarded, 0);

    // 8. Session ABI checks (deadlines, Quick Listen, enqueue_check, step_receive, simulate_xm6_reply, confirms_noise)
    assert(muffle_session_next_deadline(0, 0, 100.0, 50.0) < 0.0);
    ASSERT_NO_TRAP();
    assert(muffle_session_next_deadline(1, 0, 103.0, 100.0) == 103.0);
    ASSERT_NO_TRAP();
    assert(muffle_session_check_timeout(1, 100.0, 100.0) == 1);
    ASSERT_NO_TRAP();
    uint8_t cap_sentinel = 0;
    const uint8_t xm6_caps[2] = {0x00, 0x30};
    assert(muffle_session_enqueue_check(0, noise_cmd, 9, &xm6, 1, 1, 0, 0, 0, &cap_sentinel, 0).status == 0);
    ASSERT_NO_TRAP();
    assert(muffle_session_enqueue_check(0, noise_cmd, 9, &xm6, 0, 1, 0, 0, 0, &cap_sentinel, 0).status == 4);
    ASSERT_NO_TRAP();
    // Live EQ capability enforcement in Blood wire + session enqueue check (A5-S2-09)
    const uint8_t valid_xm6_cap[9] = {0x51, 0x04, 10, 13, 2, 0x00, 0, 0x30, 0};
    const uint8_t bad_xm6_cap[9] = {0x51, 0x04, 10, 13, 2, 0x30, 0, 0x10, 0};
    assert(muffle_wire_validate_eq_capability(valid_xm6_cap, 9, &xm6) == 1);
    ASSERT_NO_TRAP();
    assert(muffle_wire_validate_eq_capability(bad_xm6_cap, 9, &xm6) == 0);
    ASSERT_NO_TRAP();
    const uint8_t eq_set_30[4] = {0x58, 0x00, 0x30, 0x00};
    const uint8_t eq_set_31[4] = {0x58, 0x00, 0x31, 0x00};
    assert(eq_set_30 != xm6_caps && eq_set_31 != xm6_caps);
    assert(muffle_session_enqueue_check(0, eq_set_30, 4, &xm6, 1, 1, 0, 0, 0, &cap_sentinel, 0).status == 4);
    ASSERT_NO_TRAP();
    assert(muffle_session_enqueue_check(0, eq_set_31, 4, &xm6, 1, 1, 1, 10, 13, xm6_caps, 2).status == 4);
    ASSERT_NO_TRAP();
    assert(muffle_session_enqueue_check(0, eq_set_30, 4, &xm6, 1, 1, 1, 10, 13, xm6_caps, 2).status == 0);
    ASSERT_NO_TRAP();

    const uint8_t fw315[5] = {'3', '.', '1', '.', '5'};
    const uint8_t zero_lvl[9] = {0x67, 0x19, 0x01, 1, 0, 0, 0, 0, 0};
    muffle_core_session_QuickListenRestorePlan p_zero = muffle_session_plan_quick_listen_restore(fw315, 5, zero_lvl, 9);
    ASSERT_NO_TRAP();
    assert(p_zero.kind == 2 && p_zero.step_count == 0);
    const uint8_t cancel_rep[9] = {0x67, 0x19, 0x01, 1, 0, 1, 12, 0, 0};
    muffle_core_session_QuickListenRestorePlan p_two = muffle_session_plan_quick_listen_restore(fw315, 5, cancel_rep, 9);
    ASSERT_NO_TRAP();
    assert(p_two.kind == 6 && p_two.step_count == 2 && p_two.step1_mode == 2 && p_two.step1_level == 12 && p_two.step2_mode == 1);

    // XM6 raw-zero Ambient confirmation rejected (pairwise disjoint buffers per plan-r6.md, A4-S2-08)
    const uint8_t xm6_amb_zero_reply[9] = {0x67, 0x19, 0x01, 1, 1, 0, 0, 0, 0};
    const uint8_t xm6_amb_zero_latest[9] = {0x67, 0x19, 0x01, 1, 1, 0, 0, 0, 0};
    assert(xm6_amb_zero_reply != xm6_amb_zero_latest);
    assert(muffle_session_confirms_noise(xm6_amb_zero_reply, 9, 1, 0x19, 2, 0, 1, 1, 2, 0, 1, 1, xm6_amb_zero_latest, 9, 0, 0) == 0);
    ASSERT_NO_TRAP();

    // Refresh read planner ABI + exact guard check (A4-S2-09)
    memset(guarded, GUARD_BYTE, sizeof(guarded));
    muffle_core_wire_WireResult r_ref = muffle_wire_plan_refresh_reads(&xm6, guarded + LEAD_GUARD, PAYLOAD_CAP);
    ASSERT_NO_TRAP();
    assert(r_ref.status == 0 && r_ref.written == 38 && guarded[LEAD_GUARD] == 9);
    check_exact_guards(guarded, r_ref.written);

    // Quick Listen hold transition state machine ABI (A4-S2-09)
    muffle_core_session_QuickListenHoldDecision qd = muffle_session_step_quick_listen_hold(2, 0, 0, 0, 0, 0, 1, 0, 0);
    ASSERT_NO_TRAP();
    assert(qd.allowed == 1 && qd.next_source == 3 && qd.timeout_seconds == 10);

    // Remaining pure wire decoders/builders ABI + guard checks (A6-S2-08)
    const uint8_t model_rep[13] = {0x05, 0x01, 10, 'W','H','-','1','0','0','0','X','M','6'};
    muffle_core_wire_SliceSpan ms = muffle_wire_parse_model_name(model_rep, 13);
    ASSERT_NO_TRAP();
    assert(ms.valid == 1 && ms.offset == 3 && ms.length == 10);

    const uint8_t fw_rep[8] = {0x05, 0x02, 5, '3','.','1','.','5'};
    muffle_core_wire_SliceSpan fs = muffle_wire_parse_firmware(fw_rep, 8);
    ASSERT_NO_TRAP();
    assert(fs.valid == 1 && fs.offset == 3 && fs.length == 5);

    const uint8_t freq_rep[9] = {0x5B, 0x00, 2, 0x01, 0x00, 0x1F, 0x01, 0x3E, 0x80};
    int32_t freq_out[3] = {0x5A5A5A5A, 0x5A5A5A5A, 0x5A5A5A5A};
    muffle_core_wire_WireResult r_fshort = muffle_wire_parse_eq_frequencies(freq_rep, 9, freq_out, 1);
    ASSERT_NO_TRAP();
    assert(r_fshort.status == 8 && r_fshort.required == 2 && freq_out[0] == 0x5A5A5A5A);
    muffle_core_wire_WireResult r_fok = muffle_wire_parse_eq_frequencies(freq_rep, 9, freq_out, 2);
    ASSERT_NO_TRAP();
    assert(r_fok.status == 0 && r_fok.written == 2 && freq_out[0] == 31 && freq_out[1] == 16000 && freq_out[2] == 0x5A5A5A5A);

    memset(guarded, GUARD_BYTE, sizeof(guarded));
    muffle_core_wire_WireResult r_preset_cmd = muffle_wire_build_eq_preset(0x30, guarded + LEAD_GUARD, 4);
    ASSERT_NO_TRAP();
    assert(r_preset_cmd.status == 0 && r_preset_cmd.written == 4 && guarded[LEAD_GUARD] == 0x58 && guarded[LEAD_GUARD + 2] == 0x30);
    check_exact_guards(guarded, 4);

    memset(guarded, GUARD_BYTE, sizeof(guarded));
    muffle_core_wire_WireResult r_dsee_cmd = muffle_wire_build_dsee(1, guarded + LEAD_GUARD, 3);
    ASSERT_NO_TRAP();
    assert(r_dsee_cmd.status == 0 && r_dsee_cmd.written == 3 && guarded[LEAD_GUARD] == 0xE8 && guarded[LEAD_GUARD + 2] == 1);
    check_exact_guards(guarded, 3);

    // CLI preset resolver & execution planner ABI (A4-S2-09, A5-S2-08, A6-S2-06, A12-S2-03)
    const uint8_t p_codes[2] = {0x00, 0x30};
    const uint8_t p_names[12] = {0, 3, 'O','f','f', 0, 5, 'H','e','a','v','y'};
    const uint8_t p_query[5] = {'h','e','a','v','y'};
    assert(muffle_cli_resolve_preset(p_query, 5, p_codes, 2, p_names, 12) == 0x30);
    ASSERT_NO_TRAP();
    const uint8_t p_zpad[6] = {'0','x','0','0','3','0'};
    assert(muffle_cli_resolve_preset(p_zpad, 6, p_codes, 2, p_names, 12) == 0x30);
    ASSERT_NO_TRAP();
    const uint8_t p_plus[5] = {'0','x','+','3','0'};
    assert(muffle_cli_resolve_preset(p_plus, 5, p_codes, 2, p_names, 12) == 0x30);
    ASSERT_NO_TRAP();
    const uint8_t p_neg0[2] = {'-','0'};
    assert(muffle_cli_resolve_preset(p_neg0, 2, p_codes, 2, p_names, 12) == 0x00);
    ASSERT_NO_TRAP();
    const uint8_t p_neg1[2] = {'-','1'};
    assert(muffle_cli_resolve_preset(p_neg1, 2, p_codes, 2, p_names, 12) == -1);
    ASSERT_NO_TRAP();
    // Embedded NUL byte in preset name preserves 1-to-1 slots for following presets (A12-S2-03)
    const uint8_t nul_codes[2] = {0x00, 0x10};
    const uint8_t nul_names[12] = {0, 2, 'X', 0, 0, 6, 'B','r','i','g','h','t'};
    const uint8_t nul_q_bright[6] = {'b','r','i','g','h','t'};
    const uint8_t nul_q_x[2] = {'x', 0};
    assert(muffle_cli_resolve_preset(nul_q_bright, 6, nul_codes, 2, nul_names, 12) == 0x10);
    ASSERT_NO_TRAP();
    assert(muffle_cli_resolve_preset(nul_q_x, 2, nul_codes, 2, nul_names, 12) == 0x00);
    ASSERT_NO_TRAP();
    // Unicode case-folding + composed vs decomposed NFD ("Café" vs "CAFÉ" & "Cafe\u{0301}")
    const uint8_t u_codes[1] = {0x30};
    const uint8_t u_names[7] = {0, 5, 'C','a','f',0xC3,0xA9};
    const uint8_t u_query[5] = {'C','A','F',0xC3,0x89};
    assert(muffle_cli_resolve_preset(u_query, 5, u_codes, 1, u_names, 7) == 0x30);
    ASSERT_NO_TRAP();
    const uint8_t u_nfd[6] = {'C','a','f','e',0xCC,0x81};
    assert(muffle_cli_resolve_preset(u_nfd, 6, u_codes, 1, u_names, 7) == 0x30);
    ASSERT_NO_TRAP();
    // Ring-above (Å <-> A + U+030A) and caron (ǰ <-> J + U+030C) in BOTH directions (A7-S2-10)
    const uint8_t ring_codes[1] = {0x31};
    const uint8_t ring_nfc_name[4] = {0, 2, 0xC3, 0x85};
    const uint8_t ring_nfd_name[5] = {0, 3, 0x41, 0xCC, 0x8A};
    const uint8_t ring_nfd_q[3] = {0x41, 0xCC, 0x8A};
    const uint8_t ring_nfc_q[2] = {0xC3, 0x85};
    assert(muffle_cli_resolve_preset(ring_nfd_q, 3, ring_codes, 1, ring_nfc_name, 4) == 0x31);
    ASSERT_NO_TRAP();
    assert(muffle_cli_resolve_preset(ring_nfc_q, 2, ring_codes, 1, ring_nfd_name, 5) == 0x31);
    ASSERT_NO_TRAP();
    const uint8_t caron_codes[1] = {0x32};
    const uint8_t caron_nfc_name[4] = {0, 2, 0xC7, 0xB0};
    const uint8_t caron_nfd_name[5] = {0, 3, 0x4A, 0xCC, 0x8C};
    const uint8_t caron_nfd_q[3] = {0x4A, 0xCC, 0x8C};
    const uint8_t caron_nfc_q[2] = {0xC7, 0xB0};
    assert(muffle_cli_resolve_preset(caron_nfd_q, 3, caron_codes, 1, caron_nfc_name, 4) == 0x32);
    ASSERT_NO_TRAP();
    assert(muffle_cli_resolve_preset(caron_nfc_q, 2, caron_codes, 1, caron_nfd_name, 5) == 0x32);
    ASSERT_NO_TRAP();

    // Stream advance + general EQ capability decoder + queue pump planner ABI (A7-S2-02, A7-S2-03, A7-S2-09)
    uint8_t stream_buf[64];
    memset(stream_buf, 0, sizeof(stream_buf));
    const uint8_t corrupt_esc[3] = {0x3E, 0x3D, 0x2F};
    muffle_core_wire_StreamStepState ss_bad = muffle_wire_stream_advance(corrupt_esc, 3, 0, 0, 0, 0, 0, 0, stream_buf, sizeof(stream_buf));
    ASSERT_NO_TRAP();
    assert(ss_bad.frame_ready == 0 && ss_bad.in_frame == 1 && ss_bad.current_is_corrupt == 1 && ss_bad.dropped_frames == 0);

    int32_t cap_triples[12];
    for (int i = 0; i < 12; i++) cap_triples[i] = 0x5A5A5A5A;
    muffle_core_wire_EqCapabilityHeader cap_short = muffle_wire_parse_eq_capability(valid_xm6_cap, 9, 1, cap_triples, 3);
    ASSERT_NO_TRAP();
    assert(cap_short.status == 8 && cap_short.entries_required == 6 && cap_triples[0] == 0x5A5A5A5A);
    muffle_core_wire_EqCapabilityHeader cap_ok = muffle_wire_parse_eq_capability(valid_xm6_cap, 9, 1, cap_triples, 12);
    ASSERT_NO_TRAP();
    assert(cap_ok.status == 0 && cap_ok.band_count == 10 && cap_ok.level_steps == 13 && cap_ok.preset_count == 2 && cap_triples[3] == 0x30);

    muffle_core_session_PumpDecision pd_inc = muffle_session_plan_pump(0, 0, 2, 1, 1, 0, 1, eq_set_30, 4, &xm6, 1, 1, 1, 10, 13, xm6_caps, 2, 10.0, 3.0);
    ASSERT_NO_TRAP();
    assert(pd_inc.action == 3 && pd_inc.wire_status == 10);
    muffle_core_session_PumpDecision pd_ok = muffle_session_plan_pump(0, 0, 2, 1, 0, 0, 1, eq_set_30, 4, &xm6, 1, 1, 1, 10, 13, xm6_caps, 2, 10.0, 3.0);
    ASSERT_NO_TRAP();
    assert(pd_ok.action == 1 && pd_ok.deadline == 13.0);

    // Handshake progression & CLI exit-code ABI checks (A8-S2-08)
    uint8_t hs_q[4] = {0, 0, 0, 0};
    const uint8_t good_v2_hello[8] = {0x01, 0x00, 0x00, 0x02, 0x00, 0x01, 0x00, 0x00};
    muffle_core_session_HandshakeStep hs1 = muffle_session_step_handshake(1, 1, good_v2_hello, 8, hs_q, 4);
    ASSERT_NO_TRAP();
    assert(hs1.action == 1 && hs1.next_stage == 2 && hs1.query_len == 2 && hs_q[0] == 0x04 && hs_q[1] == 0x01);
    muffle_core_session_HandshakeStep hs2 = muffle_session_step_handshake(2, 1, model_rep, 13, hs_q, 4);
    ASSERT_NO_TRAP();
    assert(hs2.action == 2 && hs2.profile_id == 1);
    const int32_t expected_ec[5] = {0, 0, 1, 1, 2};
    for (uint8_t k = 0; k < 5; k++) {
        int32_t ec = muffle_cli_exit_code(k);
        ASSERT_NO_TRAP();
        assert(ec == expected_ec[k]);
    }
    const uint8_t cli_dsee[8] = {'d','s','e','e',0,'o','n',0};
    muffle_core_cli_CliCommand c_dsee = muffle_cli_parse(cli_dsee, 8);
    ASSERT_NO_TRAP();
    muffle_core_cli_CliExecutionPlan ep = muffle_cli_plan_execution(&c_dsee, &xm6, 0, 10, -1);
    ASSERT_NO_TRAP();
    assert(ep.action_kind == 6 && ep.dsee_enabled == 1);

    // Simulated XM6 reply with exact guard + short-buffer non-mutation
    const uint8_t sim_req[2] = {0x66, 0x19};
    memset(guarded, GUARD_BYTE, sizeof(guarded));
    muffle_core_wire_WireResult r_sim_short = muffle_session_simulate_xm6_reply(
        sim_req, 2, 0, 1, 2, 1, 14, 0, &in_sentinel, 0, 0, 0, &i32_sentinel, 0, 0, 0,
        guarded + LEAD_GUARD, 8
    );
    ASSERT_NO_TRAP();
    assert(r_sim_short.status == 8 && r_sim_short.required == 9);
    check_exact_guards(guarded, 0);

    muffle_core_wire_WireResult r_sim = muffle_session_simulate_xm6_reply(
        sim_req, 2, 0, 1, 2, 1, 14, 0, &in_sentinel, 0, 0, 0, &i32_sentinel, 0, 0, 0,
        guarded + LEAD_GUARD, 9
    );
    ASSERT_NO_TRAP();
    assert(r_sim.status == 0 && r_sim.written == 9 && guarded[LEAD_GUARD] == 0x67 && guarded[LEAD_GUARD + 6] == 14);
    check_exact_guards(guarded, 9);

    assert(muffle_session_ult_edit_is_safe(0, 1, 0, 0, 1, 1, 1, 1) == 0);
    ASSERT_NO_TRAP();
    assert(muffle_session_classify_panel_read(1, 0x50, 0x00, 1) == 2);
    ASSERT_NO_TRAP();

    // 9. CLI parser & formatter ABI + guard checks
    const uint8_t cli_status[7] = {'s', 't', 'a', 't', 'u', 's', 0};
    muffle_core_cli_CliCommand c_status = muffle_cli_parse(cli_status, 7);
    ASSERT_NO_TRAP();
    assert(c_status.kind == 2 && c_status.is_read_only == 1);

    memset(guarded, GUARD_BYTE, sizeof(guarded));
    muffle_core_wire_WireResult r_desc = muffle_cli_format_noise_desc(2, 15, 1, guarded + LEAD_GUARD, 39);
    ASSERT_NO_TRAP();
    assert(r_desc.status == 0 && r_desc.written == 39);
    assert(memcmp(guarded + LEAD_GUARD, "ambient sound, level 15, focus on voice", 39) == 0);
    check_exact_guards(guarded, 39);

    memset(guarded, GUARD_BYTE, sizeof(guarded));
    const uint8_t xm6_name[10] = {'W','H','-','1','0','0','0','X','M','6'};
    muffle_core_wire_WireResult r_hdr = muffle_cli_format_header(xm6_name, 10, 1, guarded + LEAD_GUARD, 10);
    ASSERT_NO_TRAP();
    assert(r_hdr.status == 0 && r_hdr.written == 10 && memcmp(guarded + LEAD_GUARD, "WH-1000XM6", 10) == 0);
    check_exact_guards(guarded, 10);

    memset(guarded, GUARD_BYTE, sizeof(guarded));
    muffle_core_wire_WireResult r_bat = muffle_cli_format_battery(1, 85, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, guarded + LEAD_GUARD, 31);
    ASSERT_NO_TRAP();
    assert(r_bat.status == 0 && r_bat.written == 31 && memcmp(guarded + LEAD_GUARD, "  battery        85% (charging)", 31) == 0);
    check_exact_guards(guarded, 31);

    memset(guarded, GUARD_BYTE, sizeof(guarded));
    const uint8_t hex_in[3] = {0x0A, 0x3E, 0xFF};
    muffle_core_wire_WireResult r_hex = muffle_cli_format_hex(hex_in, 3, guarded + LEAD_GUARD, 8);
    ASSERT_NO_TRAP();
    assert(r_hex.status == 0 && r_hex.written == 8 && memcmp(guarded + LEAD_GUARD, "0A 3E FF", 8) == 0);
    check_exact_guards(guarded, 8);

    // Int32.min widening check in muffle_cli_format_eq_line with strictly pairwise-disjoint slices (N4-S2-03, A5-S2-07, N5-S2-03)
    memset(guarded, GUARD_BYTE, sizeof(guarded));
    const uint8_t eq_nm[1] = {'X'};
    const int32_t min_freq_i32[1] = {INT32_MIN};
    const int32_t min_band_i32[1] = {INT32_MIN};
    assert(min_freq_i32 != min_band_i32);
    muffle_core_wire_WireResult r_eq_min = muffle_cli_format_eq_line(
        eq_nm, 1, 0, min_freq_i32, 1, min_band_i32, 1, guarded + LEAD_GUARD, PAYLOAD_CAP
    );
    ASSERT_NO_TRAP();
    assert(r_eq_min.status == 0 && r_eq_min.written == 43);
    assert(memcmp(guarded + LEAD_GUARD, "  equalizer      X  -2147483648:-2147483648", 43) == 0);
    check_exact_guards(guarded, 43);

    // 9b. Stage 3 metrics & scenes C-ABI, explicit zero-alloc set, guard-byte, and guarded encoder/decoder retry probes
    {
        // Zero-allocation hot Stage 3 exports (21 total):
        // hour_utc_start, accumulate_seconds, step_battery_sample, filter_valid_history,
        // rollup_day, rollup_week, rollup_month, prune_battery_segments, can_claim_notice,
        // validate_scene, plan_target, matches, plan_diff, route_shortcut,
        // plan_pinned, can_pin, plan_reorder, plan_theme_switch, plan_startup_recovery,
        // plan_upsert, plan_delete.
        uint64_t a0 = __blood_heap_allocs;
        muffle_core_metrics_EpochResult ep = muffle_metrics_hour_utc_start(2026, 12, 18, 12, 0);
        ASSERT_NO_TRAP();
        assert(ep.valid == 1 && ep.epoch_seconds == 1797595200);
        muffle_core_metrics_EpochResult ep_bad = muffle_metrics_hour_utc_start(2025, 2, 29, 0, 0);
        ASSERT_NO_TRAP();
        assert(ep_bad.valid == 0);

        double acc_s = muffle_metrics_accumulate_seconds(2500.0, 2000.0);
        ASSERT_NO_TRAP();
        assert(acc_s == 3600.0);

        muffle_core_metrics_CBatteryStepResult bs = muffle_metrics_step_battery_sample(1, 10, 0, 14400.0, 1, 15, 13800.0, 1, 1800.0, 1800.0, 10);
        ASSERT_NO_TRAP();
        assert(bs.accepted == 1 && bs.emit_segment == 1 && bs.completed_check == 1 && bs.seg_drop_percent == 5);

        muffle_core_metrics_CHourBucket hb = {2026, 12, 18, 9, 0, 1800.0};
        muffle_core_metrics_CHourBucket hb_out = {0};
        muffle_core_wire_WireResult fv = muffle_metrics_filter_valid_history(&hb, 1, 0, 0.0, &hb_out, 1);
        ASSERT_NO_TRAP();
        assert(fv.status == 0 && fv.written == 1 && hb_out.year == 2026 && hb_out.seconds == 1800.0);

        double groups[6] = {0};
        muffle_core_metrics_RollupResult dr = muffle_metrics_rollup_day(&hb, 1, 2026, 12, 18, groups, 6);
        ASSERT_NO_TRAP();
        assert(dr.status == 0 && dr.count == 6 && groups[2] == 1800.0 && dr.total_seconds == 1800.0);

        int64_t wy[7] = {2026,2026,2026,2026,2026,2026,2026};
        int64_t wm[7] = {12,12,12,12,12,12,12};
        int64_t wd[7] = {14,15,16,17,18,19,20};
        double wdays[7] = {0};
        muffle_core_metrics_RollupResult wr = muffle_metrics_rollup_week(&hb, 1, wy, 7, wm, 7, wd, 7, wdays, 7);
        ASSERT_NO_TRAP();
        assert(wr.status == 0 && wdays[4] == 1800.0 && wr.total_seconds == 1800.0);

        double mbins[5] = {0};
        muffle_core_metrics_RollupResult mr = muffle_metrics_rollup_month(&hb, 1, 2026, 12, 31, mbins, 5);
        ASSERT_NO_TRAP();
        assert(mr.status == 0 && mr.count == 5 && mbins[2] == 1800.0 && mr.total_seconds == 1800.0);

        muffle_core_metrics_CDischargeSegment seg = {819288000.0, 10800.25, 10, 1, 0, 0, 0, 14, 17, 15.125};
        muffle_core_metrics_CDischargeSegment seg_pruned = {0};
        muffle_core_wire_WireResult spr = muffle_metrics_prune_battery_segments(&seg, 1, 30, 819288000.0, &seg_pruned, 1);
        ASSERT_NO_TRAP();
        assert(spr.status == 0 && spr.written == 1 && seg_pruned.drop_percent == 10);

        uint8_t cn1 = muffle_metrics_can_claim_notice(0, 0, 0, 1, 0, 3);
        ASSERT_NO_TRAP();
        assert(cn1 == 1);
        uint8_t cn0 = muffle_metrics_can_claim_notice(0, 0, 0, 1, 1, 3);
        ASSERT_NO_TRAP();
        assert(cn0 == 0);

        const uint8_t sc_name[6] = {'C','o','d','i','n','g'};
        uint8_t vs = muffle_scenes_validate_scene(sc_name, 6, 1, 1, 12, 1, 0x31, 0);
        ASSERT_NO_TRAP();
        assert(vs == 1);
        muffle_core_scenes_CSceneTarget st = muffle_scenes_plan_target(1, 1, 1, 12, 1, 7);
        ASSERT_NO_TRAP();
        assert(st.has_noise == 1 && st.mode == 1 && st.voice == 0 && st.level == 7);
        muffle_core_scenes_CSceneMeta sm = {1, 2, 0, 6, 1, 1, 1, 0, 12, 1, 0x31, 1, 0};
        uint8_t sm_ok = muffle_scenes_matches(&sm, sc_name, 6, 1, 1, 0, 14, 1, 0x31, 1, 0);
        ASSERT_NO_TRAP();
        assert(sm_ok == 1);
        muffle_core_scenes_CSceneDiff sd = muffle_scenes_plan_diff(&sm, 1, 1, 0, 14, 1, 0x31, 1, 1);
        ASSERT_NO_TRAP();
        assert(sd.send_noise == 0 && sd.send_preset == 0 && sd.send_dsee == 1 && sd.dsee == 0);
        const uint8_t rt_id[6] = {'l','i','s','t','e','n'};
        muffle_core_scenes_CShortcutRoute rt = muffle_scenes_route_shortcut(rt_id, 6);
        ASSERT_NO_TRAP();
        assert(rt.kind == 1);
        uint32_t pin_idx[3] = {9, 9, 9};
        muffle_core_wire_WireResult pp = muffle_scenes_plan_pinned(&sm, 1, pin_idx, 3);
        ASSERT_NO_TRAP();
        assert(pp.status == 0 && pp.written == 1 && pin_idx[0] == 0);
        uint8_t cp = muffle_scenes_can_pin(&sm, 1, 0, 0);
        ASSERT_NO_TRAP();
        assert(cp == 1);
        muffle_core_scenes_CReorderPlan rp = muffle_scenes_plan_reorder(3, 0, 1);
        ASSERT_NO_TRAP();
        assert(rp.valid == 1 && rp.target_index == 1);
        uint8_t th = muffle_scenes_plan_theme_switch(0, 1);
        ASSERT_NO_TRAP();
        assert(th == 2);
        uint8_t srp = muffle_scenes_plan_startup_recovery(1, 0, 0, 1);
        ASSERT_NO_TRAP();
        assert(srp == 2);
        muffle_core_scenes_CSceneCrudPlan cu_new = muffle_scenes_plan_upsert(&sm, 1, 99, 99);
        ASSERT_NO_TRAP();
        assert(cu_new.action == 1 && cu_new.target_index == 1);
        muffle_core_scenes_CSceneCrudPlan cu_upd = muffle_scenes_plan_upsert(&sm, 1, sm.id_hi, sm.id_lo);
        ASSERT_NO_TRAP();
        assert(cu_upd.action == 2 && cu_upd.target_index == 0);
        muffle_core_scenes_CSceneCrudPlan cd_ok = muffle_scenes_plan_delete(&sm, 1, sm.id_hi, sm.id_lo);
        ASSERT_NO_TRAP();
        assert(cd_ok.action == 3 && cd_ok.target_index == 0);
        muffle_core_scenes_CSceneCrudPlan cd_miss = muffle_scenes_plan_delete(&sm, 1, 99, 99);
        ASSERT_NO_TRAP();
        assert(cd_miss.action == 0);
        assert(__blood_heap_allocs == a0); // 0 heap allocations across all 21 hot zero-alloc Stage 3 exports!

        // Allocating Stage 3 exports: merge_prune_history, format_*, battery_predict/evaluate, validate_library (N-S3-05, A-S3-14)
        muffle_core_metrics_CHourBucket hb_pair[2] = {
            {2026, 12, 18, 9, 0, 2000.0},
            {2026, 12, 18, 9, 0, 2500.0}
        };
        muffle_core_metrics_CHourBucket hb_merged[2] = {0};
        muffle_core_wire_WireResult mp = muffle_metrics_merge_prune_history(hb_pair, 2, 0, 0.0, hb_merged, 2);
        ASSERT_NO_TRAP();
        assert(mp.status == 0 && mp.written == 1 && hb_merged[0].seconds == 3600.0);

        memset(guarded, GUARD_BYTE, sizeof(guarded));
        muffle_core_wire_WireResult f_short = muffle_metrics_format_short_duration(5400.0, 0, guarded + LEAD_GUARD, 2);
        ASSERT_NO_TRAP();
        assert(f_short.status == 8 && f_short.required == 6);
        check_exact_guards(guarded, 0);
        muffle_core_wire_WireResult f_ok = muffle_metrics_format_short_duration(5400.0, 0, guarded + LEAD_GUARD, 6);
        ASSERT_NO_TRAP();
        assert(f_ok.status == 0 && f_ok.written == 6 && memcmp(guarded + LEAD_GUARD, "1h 30m", 6) == 0);
        check_exact_guards(guarded, 6);

        memset(guarded, GUARD_BYTE, sizeof(guarded));
        muffle_core_wire_WireResult f_spk = muffle_metrics_format_spoken_duration(3660.0, guarded + LEAD_GUARD, PAYLOAD_CAP);
        ASSERT_NO_TRAP();
        assert(f_spk.status == 0 && f_spk.written == 15 && memcmp(guarded + LEAD_GUARD, "1 hour 1 minute", 15) == 0);
        check_exact_guards(guarded, f_spk.written);

        memset(guarded, GUARD_BYTE, sizeof(guarded));
        muffle_core_wire_WireResult f_fr = muffle_metrics_format_relative_freshness(7200.0, guarded + LEAD_GUARD, PAYLOAD_CAP);
        ASSERT_NO_TRAP();
        assert(f_fr.status == 0 && f_fr.written == 14 && memcmp(guarded + LEAD_GUARD, "Updated 2h ago", 14) == 0);
        check_exact_guards(guarded, f_fr.written);

        muffle_core_metrics_CBatteryEvalConfig bcfg = {10, 3, 10, 30, 900.0, 2.0, 0.5, 1, 0, 0,0,0,0,0,0};
        muffle_core_metrics_CDischargeSegment bsegs[3] = {
            {819200000.0, 10800.0, 10, 0, 0,0,0, 0, 0, 0.0},
            {819240000.0, 10800.0, 10, 0, 0,0,0, 0, 0, 0.0},
            {819280000.0, 10800.0, 10, 0, 0,0,0, 0, 0, 0.0}
        };
        muffle_core_metrics_CBatteryPredResult bp = muffle_metrics_battery_predict(bsegs, 3, 819288000.0, 70, 0, &bcfg);
        ASSERT_NO_TRAP();
        assert(bp.has_range == 1 && bp.suppression_kind == 0 && bp.range_low == 18 && bp.range_high == 18);
        muffle_core_metrics_CBatteryEvalResult be = muffle_metrics_battery_evaluate(bsegs, 3, 819288000.0, 1, 0, 1, 1, 70, 0, 819288000.0, 1, 5.0, &bcfg);
        ASSERT_NO_TRAP();
        assert(be.suppression_kind == 0 && be.has_range == 1 && be.range_low == 18 && be.range_high == 18);

        uint8_t vl = muffle_scenes_validate_library(&sm, 1, sc_name, 6);
        ASSERT_NO_TRAP();
        assert(vl == 1);

        // Guard-byte + short-buffer non-mutation retry probes for BOTH ENCODING AND DECODING (history, battery, index)
        memset(guarded, GUARD_BYTE, sizeof(guarded));
        muffle_core_wire_WireResult hj_short = muffle_metrics_encode_history_json(1, &hb, 1, guarded + LEAD_GUARD, 4);
        ASSERT_NO_TRAP();
        assert(hj_short.status == 8 && hj_short.required > 4 && hj_short.required <= PAYLOAD_CAP);
        check_exact_guards(guarded, 0);
        muffle_core_wire_WireResult hj_ok = muffle_metrics_encode_history_json(1, &hb, 1, guarded + LEAD_GUARD, hj_short.required);
        ASSERT_NO_TRAP();
        assert(hj_ok.status == 0 && hj_ok.written == hj_short.required);
        check_exact_guards(guarded, hj_ok.written);

        // Short-buffer decode_history_json (0-len caller buffer untouched -> retry succeeds)
        muffle_core_metrics_CHourBucket hb_dec[2];
        memset(hb_dec, GUARD_BYTE, sizeof(hb_dec));
        muffle_core_metrics_JsonCodecResult hjd_short = muffle_metrics_decode_history_json(guarded + LEAD_GUARD, hj_ok.written, 1, hb_dec, 0);
        ASSERT_NO_TRAP();
        assert(hjd_short.status == 3 && hjd_short.count == 1);
        for (size_t gi = 0; gi < sizeof(hb_dec); gi++) assert(((uint8_t *)hb_dec)[gi] == GUARD_BYTE);
        muffle_core_metrics_JsonCodecResult hjd = muffle_metrics_decode_history_json(guarded + LEAD_GUARD, hj_ok.written, 1, hb_dec, 1);
        ASSERT_NO_TRAP();
        assert(hjd.status == 0 && hjd.count == 1 && hb_dec[0].year == 2026 && hb_dec[0].seconds == 1800.0);
        for (size_t gi = sizeof(hb_dec[0]); gi < sizeof(hb_dec); gi++) assert(((uint8_t *)hb_dec)[gi] == GUARD_BYTE);

        const uint8_t future_json[] = "{\"schemaVersion\":99,\"buckets\":[]}";
        muffle_core_metrics_JsonCodecResult hjf = muffle_metrics_decode_history_json(future_json, sizeof(future_json) - 1, 1, hb_dec, 1);
        ASSERT_NO_TRAP();
        assert(hjf.status == 1 && hjf.found_version == 99);

        // Battery JSON encode + short-buffer decode non-mutation + retry
        memset(guarded, GUARD_BYTE, sizeof(guarded));
        muffle_core_wire_WireResult bj_short = muffle_metrics_encode_battery_json(1, &seg, 1, 1, 62, 0, 819288000.0, guarded + LEAD_GUARD, 8);
        ASSERT_NO_TRAP();
        assert(bj_short.status == 8 && bj_short.required > 8 && bj_short.required <= PAYLOAD_CAP);
        check_exact_guards(guarded, 0);
        muffle_core_wire_WireResult bj_ok = muffle_metrics_encode_battery_json(1, &seg, 1, 1, 62, 0, 819288000.0, guarded + LEAD_GUARD, bj_short.required);
        ASSERT_NO_TRAP();
        assert(bj_ok.status == 0 && bj_ok.written == bj_short.required);
        check_exact_guards(guarded, bj_ok.written);

        muffle_core_metrics_CDischargeSegment seg_dec[2];
        memset(seg_dec, GUARD_BYTE, sizeof(seg_dec));
        muffle_core_metrics_JsonCodecResult bjd_short = muffle_metrics_decode_battery_json(guarded + LEAD_GUARD, bj_ok.written, 1, seg_dec, 0);
        ASSERT_NO_TRAP();
        assert(bjd_short.status == 3 && bjd_short.count == 1);
        for (size_t gi = 0; gi < sizeof(seg_dec); gi++) assert(((uint8_t *)seg_dec)[gi] == GUARD_BYTE);
        muffle_core_metrics_JsonCodecResult bjd = muffle_metrics_decode_battery_json(guarded + LEAD_GUARD, bj_ok.written, 1, seg_dec, 1);
        ASSERT_NO_TRAP();
        assert(bjd.status == 0 && bjd.count == 1 && bjd.has_last_reading == 1 && bjd.last_percent == 62);
        assert(seg_dec[0].duration_seconds == 10800.25 && seg_dec[0].has_check == 1 && seg_dec[0].check_actual_hours == 15.125);
        for (size_t gi = sizeof(seg_dec[0]); gi < sizeof(seg_dec); gi++) assert(((uint8_t *)seg_dec)[gi] == GUARD_BYTE);

        // Index JSON encode + BOTH record-short AND string-short decode non-mutation + retry
        const uint8_t idx_strs[] = "dev1\"XM6\"\\Pro";
        muffle_core_metrics_CDeviceRecordMeta dm = {1, 0, 1, 0, 2, 0, 0, 0, 819288000.0, 819288000.0, 0, 4, 4, 9};
        memset(guarded, GUARD_BYTE, sizeof(guarded));
        muffle_core_wire_WireResult ij_short = muffle_metrics_encode_index_json(1, 2, &dm, 1, idx_strs, 13, guarded + LEAD_GUARD, 8);
        ASSERT_NO_TRAP();
        assert(ij_short.status == 8 && ij_short.required > 8 && ij_short.required <= PAYLOAD_CAP);
        check_exact_guards(guarded, 0);
        muffle_core_wire_WireResult ij_ok = muffle_metrics_encode_index_json(1, 2, &dm, 1, idx_strs, 13, guarded + LEAD_GUARD, ij_short.required);
        ASSERT_NO_TRAP();
        assert(ij_ok.status == 0 && ij_ok.written == ij_short.required);
        check_exact_guards(guarded, ij_ok.written);

        muffle_core_metrics_CDeviceRecordMeta dm_dec[2];
        uint8_t str_dec[64];
        memset(dm_dec, GUARD_BYTE, sizeof(dm_dec));
        memset(str_dec, GUARD_BYTE, sizeof(str_dec));
        // 1) Record buffer too small (0), string buffer sufficient
        muffle_core_metrics_JsonCodecResult ijd_rs = muffle_metrics_decode_index_json(guarded + LEAD_GUARD, ij_ok.written, 1, dm_dec, 0, str_dec, sizeof(str_dec));
        ASSERT_NO_TRAP();
        assert(ijd_rs.status == 3 && ijd_rs.count == 1 && ijd_rs.required_bytes == 13);
        for (size_t gi = 0; gi < sizeof(dm_dec); gi++) assert(((uint8_t *)dm_dec)[gi] == GUARD_BYTE);
        for (size_t gi = 0; gi < sizeof(str_dec); gi++) assert(str_dec[gi] == GUARD_BYTE);
        // 2) Record buffer sufficient, string buffer too small (required - 1 = 12)
        muffle_core_metrics_JsonCodecResult ijd_ss = muffle_metrics_decode_index_json(guarded + LEAD_GUARD, ij_ok.written, 1, dm_dec, 1, str_dec, 12);
        ASSERT_NO_TRAP();
        assert(ijd_ss.status == 3 && ijd_ss.count == 1 && ijd_ss.required_bytes == 13);
        for (size_t gi = 0; gi < sizeof(dm_dec); gi++) assert(((uint8_t *)dm_dec)[gi] == GUARD_BYTE);
        for (size_t gi = 0; gi < sizeof(str_dec); gi++) assert(str_dec[gi] == GUARD_BYTE);
        // 3) Exact fit -> succeeds and leaves trailing guards intact
        muffle_core_metrics_JsonCodecResult ijd = muffle_metrics_decode_index_json(guarded + LEAD_GUARD, ij_ok.written, 1, dm_dec, 1, str_dec, 13);
        ASSERT_NO_TRAP();
        assert(ijd.status == 0 && ijd.count == 1 && ijd.required_bytes == 13 && ijd.next_alias_number == 2 && dm_dec[0].notice_state == 2);
        assert(dm_dec[0].alias_len == 9 && memcmp(str_dec + dm_dec[0].alias_offset, "\"XM6\"\\Pro", 9) == 0);
        for (size_t gi = sizeof(dm_dec[0]); gi < sizeof(dm_dec); gi++) assert(((uint8_t *)dm_dec)[gi] == GUARD_BYTE);
        for (size_t gi = 13; gi < sizeof(str_dec); gi++) assert(str_dec[gi] == GUARD_BYTE);
    }

    // 9b. Stage 4 UI State ABI checks (0 hot allocs across all 10 muffle_ui_* exports + exact guards + short-buffer non-mutation)
    {
        const int32_t eq_prev[10] = {6, 6, 6, 4, 0, -4, -3, -2, -1, -2};
        const int32_t eq_next[10] = {6, 6, 4, 4, 0, -4, -3, -2, -1, 0};
        const double eq_gains[10] = {6.0, 6.0, 6.0, 4.0, 0.0, -4.0, -3.0, -2.0, -1.0, -2.0};
        const double hist_bars[6] = {1200.0, 2400.0, 600.0, 0.0, 1800.0, 0.0};
        double terrain_buf[800];
        double hist_out[8];

        uint64_t ui_a0 = __blood_heap_allocs;
        uint64_t ui_b0 = __blood_heap_bytes;
        for (int iter = 0; iter < 50; iter++) {
            assert(muffle_ui_eq_clamp_band(9, 6) == 6);
            ASSERT_NO_TRAP();
            muffle_core_ui_state_CEqDragResult dr = muffle_ui_eq_drag_gain(45.5, 76.0, 6);
            ASSERT_NO_TRAP();
            assert(dr.valid == 1 && dr.snapped_gain == 0);

            uint32_t mask = muffle_ui_eq_changed_mask(eq_prev, 10, eq_next, 10);
            ASSERT_NO_TRAP();
            assert(mask == ((1u << 2) | (1u << 9)));

            muffle_core_ui_state_CEqBandFocus bf = muffle_ui_eq_band_focus(eq_gains, 10, -1, 1);
            ASSERT_NO_TRAP();
            assert(bf.peak_index == 2 && bf.hot_index == 2);

            memset(terrain_buf, GUARD_BYTE, sizeof(terrain_buf));
            muffle_core_ui_state_CTerrainResult tr_short = muffle_ui_eq_terrain_project(eq_gains, 10, 220.0, 76.0, 6.0, 42, 9, terrain_buf, 10);
            ASSERT_NO_TRAP();
            assert(tr_short.status == 8 && tr_short.required_f64 == 794);
            for (size_t gi = 0; gi < sizeof(terrain_buf); gi++) assert(((uint8_t *)terrain_buf)[gi] == GUARD_BYTE);

            muffle_core_ui_state_CTerrainResult tr_ok = muffle_ui_eq_terrain_project(eq_gains, 10, 220.0, 76.0, 6.0, 42, 9, terrain_buf, 794);
            ASSERT_NO_TRAP();
            assert(tr_ok.status == 0 && tr_ok.grid_points == 387 && tr_ok.node_points == 10);
            for (size_t gi = 794 * sizeof(double); gi < sizeof(terrain_buf); gi++) assert(((uint8_t *)terrain_buf)[gi] == GUARD_BYTE);

            muffle_core_ui_state_CBatteryPresentation bp = muffle_ui_battery_presentation(15, 0, 0);
            ASSERT_NO_TRAP();
            assert(bp.symbol_code == 2 && bp.panel_color_code == 2 && bp.dome_color_code == 4);

            muffle_core_ui_state_CBatteryIndicator bi = muffle_ui_battery_indicator(1, 3, 0, 0, 0, 0, 0);
            ASSERT_NO_TRAP();
            assert(bi.indicator_kind == 2 && bi.has_progress == 1 && bi.completed_or_done == 3 && bi.total_steps == 5);

            muffle_core_ui_state_CPanelPalette pal = muffle_ui_panel_palette(2);
            ASSERT_NO_TRAP();
            assert(pal.ground == 0x0C070Au && pal.has_hot_accent == 1 && pal.hot_accent == 0xFF5E68u);

            muffle_core_ui_state_CBloodMoonFrame bm = muffle_ui_blood_moon_frame(12.0, 398.0, 340.0);
            ASSERT_NO_TRAP();
            assert(bm.visible == 1 && bm.settled == 0 && bm.has_ledge == 1 && bm.has_channels == 1);

            memset(hist_out, GUARD_BYTE, sizeof(hist_out));
            muffle_core_ui_state_CHistoryChartLayout hc_short = muffle_ui_history_chart_layout(hist_bars, 6, -1, 4, hist_out, 3);
            ASSERT_NO_TRAP();
            assert(hc_short.status == 8 && hc_short.bar_count == 6);
            for (size_t gi = 0; gi < sizeof(hist_out); gi++) assert(((uint8_t *)hist_out)[gi] == GUARD_BYTE);

            muffle_core_ui_state_CHistoryChartLayout hc_ok = muffle_ui_history_chart_layout(hist_bars, 6, -1, 4, hist_out, 6);
            ASSERT_NO_TRAP();
            assert(hc_ok.status == 0 && hc_ok.effective_active == 4 && hc_ok.is_empty == 0);
            assert(hist_out[1] == 1.0 && hist_out[0] == 0.5);
            for (size_t gi = 6 * sizeof(double); gi < sizeof(hist_out); gi++) assert(((uint8_t *)hist_out)[gi] == GUARD_BYTE);
        }
        assert(__blood_heap_allocs == ui_a0);
        assert(__blood_heap_bytes == ui_b0);
    }

    // A short buffer or a mismatch at EOF must not expose earlier rows, even when some fit.
    {
        #define H_ROW "{\"key\":{\"day\":29,\"hour\":23,\"month\":2,\"utcOffsetSeconds\":-18000,\"year\":2024},\"seconds\":13.25}"
        #define B_ROW "{\"dropPercent\":2,\"durationSeconds\":12.5,\"recordedAt\":\"2024-02-29T23:59:59Z\"}"
        #define B_CAL "{\"calibrationCheck\":{\"actualHoursToEndpoint\":3.25,\"predictedHighHours\":5,\"predictedLowHours\":2},\"dropPercent\":1,\"durationSeconds\":20,\"recordedAt\":\"2024-02-29T23:59:58Z\"}"
        #define READING "\"lastReading\":{\"charging\":true,\"percent\":26,\"recordedAt\":\"2001-01-01T00:00:00Z\"}"
        const uint8_t history[] = "{\"buckets\":[" H_ROW "," H_ROW "],\"schemaVersion\":1}";
        const uint8_t battery[] = "{" READING ",\"schemaVersion\":1,\"segments\":[" B_CAL "," B_ROW "]}";
        const uint8_t future[] = "{\"buckets\":[" H_ROW ",{}],\"schemaVersion\":99}";
        const uint8_t bad[] = "{\"schemaVersion\":1,\"segments\":[" B_ROW "," B_ROW "],\"segments\":[]}";
        muffle_core_metrics_CHourBucket h[3];
        muffle_core_metrics_CDischargeSegment b[3];
        memset(h, GUARD_BYTE, sizeof(h));
        memset(b, GUARD_BYTE, sizeof(b));
        // Pass overlapping, aligned storage. Even an empty-looking prefix must trap at entry.
        (void)muffle_metrics_decode_history_json((uint8_t *)h, sizeof(h), 1, h, 1);
        assert(blood_last_trap_code() != 0);
        assert(muffle_wire_version() == 1);
        ASSERT_NO_TRAP();
        (void)muffle_metrics_decode_battery_json((uint8_t *)b, sizeof(b), 1, b, 1);
        assert(blood_last_trap_code() != 0);
        assert(muffle_wire_version() == 1);
        ASSERT_NO_TRAP();
        for (size_t cap = 0; cap < 2; cap++) {
            muffle_core_metrics_JsonCodecResult hr = muffle_metrics_decode_history_json(history, sizeof(history)-1, 1, h, cap);
            ASSERT_NO_TRAP();
            assert(hr.status == 3 && hr.count == 2 && hr.found_version == 1);
            muffle_core_metrics_JsonCodecResult br = muffle_metrics_decode_battery_json(battery, sizeof(battery)-1, 1, b, cap);
            ASSERT_NO_TRAP();
            assert(br.status == 3 && br.count == 2 && br.found_version == 1 && br.has_last_reading == 1);
            assert(br.last_percent == 26 && br.last_charging == 1 && br.last_recorded_ref == 0.0);
            for (size_t i = 0; i < sizeof(h); i++) assert(((uint8_t *)h)[i] == GUARD_BYTE);
            for (size_t i = 0; i < sizeof(b); i++) assert(((uint8_t *)b)[i] == GUARD_BYTE);
        }
        muffle_core_metrics_JsonCodecResult newer = muffle_metrics_decode_history_json(future, sizeof(future)-1, 1, h, 3);
        ASSERT_NO_TRAP();
        assert(newer.status == 1 && newer.found_version == 99);
        muffle_core_metrics_JsonCodecResult duplicate = muffle_metrics_decode_battery_json(bad, sizeof(bad)-1, 1, b, 3);
        ASSERT_NO_TRAP();
        assert(duplicate.status == 2);
        muffle_core_metrics_JsonCodecResult truncated = muffle_metrics_decode_history_json(history, sizeof(history)-2, 1, h, 3);
        ASSERT_NO_TRAP();
        assert(truncated.status == 2);
        truncated = muffle_metrics_decode_battery_json(battery, sizeof(battery)-2, 1, b, 3);
        ASSERT_NO_TRAP();
        assert(truncated.status == 2);
        // Small arrays can reuse existing storage. Force a fresh allocation for the OOM checks.
        enum { row_count = 4096 };
        uint8_t *many = malloc(256 + row_count * (sizeof(H_ROW) + sizeof(B_ROW)));
        assert(many);
        size_t bytes = 0;
        #define APPEND_LITERAL(s) do { memcpy(many + bytes, (s), sizeof(s)-1); bytes += sizeof(s)-1; } while (0)
        APPEND_LITERAL("{\"schemaVersion\":1,\"segments\":[");
        for (size_t i = 0; i < row_count; i++) {
            if (i) APPEND_LITERAL(",");
            APPEND_LITERAL(B_ROW);
        }
        APPEND_LITERAL("]}");
        fail_alloc = 1;
        (void)muffle_metrics_decode_battery_json(many, bytes, 1, b, 3);
        int battery_trap = blood_last_trap_code();
        fail_alloc = 0;
        assert(battery_trap != 0);
        bytes = 0;
        APPEND_LITERAL("{\"buckets\":[");
        for (size_t i = 0; i < row_count; i++) {
            if (i) APPEND_LITERAL(",");
            APPEND_LITERAL(H_ROW);
        }
        APPEND_LITERAL("],\"schemaVersion\":1}");
        #undef APPEND_LITERAL
        fail_alloc = 1;
        (void)muffle_metrics_decode_history_json(many, bytes, 1, h, 3);
        int history_trap = blood_last_trap_code();
        fail_alloc = 0;
        assert(history_trap != 0);
        free(many);
        for (size_t i = 0; i < sizeof(h); i++) assert(((uint8_t *)h)[i] == GUARD_BYTE);
        for (size_t i = 0; i < sizeof(b); i++) assert(((uint8_t *)b)[i] == GUARD_BYTE);

        muffle_core_metrics_JsonCodecResult hr = muffle_metrics_decode_history_json(history, sizeof(history)-1, 1, h, 3);
        ASSERT_NO_TRAP();
        assert(hr.status == 0 && hr.count == 2 && h[1].seconds == 13.25 && h[0].utc_offset == -18000);
        muffle_core_metrics_JsonCodecResult br = muffle_metrics_decode_battery_json(battery, sizeof(battery)-1, 1, b, 3);
        ASSERT_NO_TRAP();
        assert(br.status == 0 && br.count == 2 && br.has_last_reading == 1 && b[1].duration_seconds == 12.5);
        assert(b[0].has_check == 1 && b[0].check_actual_hours == 3.25 && b[0].check_high_hours == 5);
        assert(b[0].check_low_hours == 2 && b[1].has_check == 0);
        for (size_t i = 2*sizeof(h[0]); i < sizeof(h); i++) assert(((uint8_t *)h)[i] == GUARD_BYTE);
        for (size_t i = 2*sizeof(b[0]); i < sizeof(b); i++) assert(((uint8_t *)b)[i] == GUARD_BYTE);
        #undef H_ROW
        #undef B_ROW
        #undef B_CAL
        #undef READING
    }

    // 10. Trap + recovery test: NULL slice pointer with non-zero len triggers Blood trap cleanly
    (void)muffle_wire_checksum(NULL, 4);
    assert(blood_last_trap_code() != 0);
    assert(blood_last_trap_msg() != NULL);
    assert(muffle_wire_version() == 1);
    ASSERT_NO_TRAP();

    // 11. Aliased input/output slice trap + recovery test
    memset(guarded, 0x00, sizeof(guarded));
    guarded[LEAD_GUARD] = 0x68;
    (void)muffle_wire_frame_raw(0x0C, 0, guarded + LEAD_GUARD, 4, guarded + LEAD_GUARD, 32);
    assert(blood_last_trap_code() != 0);
    assert(blood_last_trap_msg() != NULL);
    assert(muffle_wire_version() == 1);
    ASSERT_NO_TRAP();

    // 12. Allocation-failure trap + recovery check on allocating CLI parser export
    uint8_t many_tokens[4096];
    for (size_t i = 0; i < sizeof(many_tokens); i += 2) {
        many_tokens[i] = 'a';
        many_tokens[i + 1] = 0;
    }
    fail_alloc = 1;
    (void)muffle_cli_parse(many_tokens, sizeof(many_tokens));
    int oom_trap = blood_last_trap_code();
    fail_alloc = 0;
    assert(oom_trap != 0);
    assert(blood_last_trap_msg() != NULL);
    muffle_core_cli_CliCommand c_after = muffle_cli_parse(cli_status, 7);
    ASSERT_NO_TRAP();
    assert(c_after.kind == 2 && c_after.is_read_only == 1);

    blood_thread_leave();
    printf("ControlABI C11 probe PASSED (0 hot allocs, exact guards, escaped retries, NULL/alias/OOM trap recovery intact)\n");
    return 0;
}
