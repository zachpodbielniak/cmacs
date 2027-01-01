#!/usr/bin/env bash
#
# cmacs-clawtilla-parity.sh - the cmacs clawtilla client answers for the
# same daemon as the GTK one, so it should reach the same parts of it.
#
# Copyright (C) 2026 Zach Podbielniak
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# This file is part of CMacs.
#
# clawtilla ships tools/clawt-client-parity.sh, which compares its GTK
# and web clients across five layers and fails when a capability exists
# in only one of them.  That script lives in clawtilla and greps
# clients/gtk and clients/web; it cannot reach a client in another
# repository, and clawtilla should not have to know where cmacs is.
#
# So the third comparison lives here, against the same data sources --
# deps/clawtilla's daemon sources and its GTK client -- and applies the
# same rule in the same spirit: a capability the GTK client has and this
# one does not is a failure, not a to-do somebody remembers.
#
# Two clients drifting apart is invisible.  Nothing breaks, nothing
# warns, and somebody finds out by reaching for the half that was not
# built.

set -euo pipefail

CDPATH=

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLAWT="${ROOT}/deps/clawtilla"
GTK_DIR="${CLAWT}/clients/gtk"
LISP_DIR="${ROOT}/lisp/cmacs"

work=""

# shellcheck disable=SC2329  # invoked by the EXIT trap below
cleanup () {
    [[ -n "${work}" ]] && rm -rf "${work}"
}

trap cleanup EXIT

if [[ ! -d "${GTK_DIR}" ]]
then
    echo "parity: ${GTK_DIR} is not checked out; skipping" >&2
    exit 0
fi

work="$(mktemp -d)"
failures=0

#
# Kinds the cmacs client is allowed to lack, each with the reason.
#
# An entry here is a decision, not a to-do.  Anything without a reason
# somebody would agree with belongs in the client instead.
#
declare -A MAY_LACK=(
    ["agent.file_read"]="same capability, different mechanism: /edit opens the file in a buffer, which is the better answer when the client IS the editor"
    ["agent.file_write"]="the other half of the same; the buffer is saved back through the same frame the GTK client would have used"
)

#
# Interface affordances, which touch no shared symbol and so cannot be
# found by grepping for one.  A marker per client.
#
# This layer is honest about its limit: it catches one half being
# removed or never written, and it cannot catch a feature nobody
# declared.
#
declare -A AFFORDANCES=(
    ["unread marker"]="clawt-unread-badge|cmacs-clawtilla-unread"
    ["unread rule"]="clawt_unread_should_count|unread-should-count"
    ["alert arrives read"]="clawt_alert_arrives_read|alert-arrives-read"
    ["alerts surface"]="build_alerts_panel|clawtilla-alerts-mode"
    ["team tally"]="clawt_team_tally|team-tally"
    ["fleet warnings"]="append_warning_rows|fleet--warnings"
    ["day dividers"]="day_divider|new-day"
    ["message runs"]="clawt_chat_run_is_start|run-is-start"
    ["transcript stamps"]="clawt_chat_time_label|time-label"
    ["markdown rendering"]="clawt_markdown_to_pango|render-markdown"
    ["live turn steps"]="clawt_gtk_steps_add|draw-activity"
    ["tool run collapsing"]="clawt_turn_step_run_summary|step-summary"
    ["steps merged into history"]="clawt_turn_step_precedes|append-steps-before"
    ["follow the live edge"]="clawt_transcript_is_at_bottom|chat--at-end-p"
    ["transcript measure"]="adw_clamp_new|clawtilla-measure"
    ["computer types"]="clawt_computer_type_count|computer-type"
    ["measure units"]="clawt_measure_unit_count|measure-unit"
    ["import modes"]="clawt_import_mode_count|import-mode"
    ["palettes from disk"]="clawt_appearance_scheme_count|appearance-scheme"
    ["connection reachability"]="clawt_connection_probe|link-notice"
    ["decision inbox"]="build_decision_page|decision"
    ["activity page"]="clawt_gtk_build_activity_page|section--draw-activity"
    ["activity elapsed"]="clawt_activity_elapsed_label|activity-elapsed"
    ["activity stop prompt"]="clawt_activity_stop_prompt|activity-stop-prompt"
    ["fleet page"]="clawt_gtk_build_fleet_page|section--draw-fleet"
    ["fleet summary"]="clawt_usage_fleet_summary|fleet-view"
    ["fleet payload"]="clawt_usage_fleet_payload|fleet-payload"
    ["fleet stop idle"]="clawt_usage_fleet_row_stoppable|fleet-stop-idle"
    ["fleet periods"]="clawt_usage_period_count|usage-period"
    ["browser view"]="clawt_gtk_build_browser_view|computer--draw-browser"
    ["browser session line"]="clawt_browser_session_line|browser-line"
    ["account picker"]="account_row_build|agent-account"
    ["shared computer picker"]="use_row_build|agent-use-computer"
    ["action rules"]="policy_row|agent-policy"
    ["routine model"]="dialog->model_row|\"agent\" \"model\""
    ["routine read-only"]="read_only_row|\"read_only\""
    ["routine proactive"]="proactive_row|\"proactive\""
    ["routine locked"]="locked_row|\"locked\""

    # -- clawtilla 0.52: the notification list and the read marks are
    #    the daemon's, and so are the words around them.
    ["bell count"]="clawt_notice_list_badge|notice-badge"
    ["muted agents"]="clawt_notice_list_mutes|notice-mutes"
    ["mute menu label"]="clawt_agent_menu_mute_label|menu-mute-label"
    ["mark-read menu label"]="clawt_agent_menu_read_label|menu-read-label"
    ["unread from the daemon"]="clawt_unread_seed|unread-seed"
    ["unread total less mutes"]="clawt_unread_total|unread-total"
    ["new-messages rule"]="clawt_unread_rule_index|unread-rule-index"
    ["room subtitle"]="clawt_room_sidebar_subtitle|room-subtitle"
    ["task tree budget alert"]="clawt_loop_guard_tree_alert_text|tree-alert"

    # -- tasks, broken runs, projects, spending.
    ["task list caption"]="clawt_task_list_caption|task-caption"
    ["task state tone"]="clawt_task_state_tone|task-state"
    ["task waiting caption"]="clawt_task_waiting_caption|task-waiting"
    ["task thread summary"]="clawt_task_thread_summary|task-thread"
    ["incident recipients"]="clawt_incident_recipient_count|incident-recipient"
    ["review-by choices"]="clawt_gtk_review_by_row_new|review-by"
    ["ledger rows"]="clawt_usage_ledger_row_subtitle|ledger-view"
    ["ledger csv"]="clawt_usage_ledger_csv|ledger-csv"
    ["ledger grouping"]="clawt_usage_group_count|usage-group"

    # -- files sent in a conversation.
    ["attachment block"]="clawt_attachment_block_new|attachment-block"
    ["conversation files"]="clawt_gtk_show_conversation_files|cmacs-clawtilla-files"

    # -- devices, pairing, and which daemon a client starts on.
    ["device code grouping"]="clawt_device_code_display|device-code"
    ["device countdown"]="clawt_device_countdown_text|device-countdown"
    ["device seen"]="clawt_device_seen_text|device-seen"
    ["device row action"]="clawt_device_row_action|device-action"
    ["pairing QR code"]="clawt_gtk_qr_texture|qr-modules"
    ["pair with a code"]="clawt_connection_new_paired|cmacs-clawtilla--pair"
    ["resume the last daemon"]="clawt_connection_choose|connection-choice"
    ["remember the daemon"]="clawt_connection_last_save|remember-connection"
    ["offer the local daemon"]="clawt_connection_offer_local|offer-local"

    # -- the transcript's marks, and decisions asked in it.
    ["message folding"]="clawt_chat_should_fold|chat-fold"
    ["steered mark"]="clawt_message_steered_label|'steered"
    ["interrupted mark"]="clawt_message_interrupted_label|'interrupted"
    ["acknowledged mark"]="clawt_message_ack_label|'ack"
    ["consultation mark"]="clawt_message_consult_label|message-consult"
    ["waiting note"]="clawt_message_waiting_note|message-waiting"
    ["crosstalk mark"]="clawt_crosstalk_mark_label|'crosstalk"
    ["round label"]="clawt_round_label|round-label"
    ["round skips"]="clawt_round_skip_note|round-skip"
    ["inline decisions"]="clawt_gtk_inline_decision_append|chat--draw-decisions"
    ["decision routing"]="clawt_decision_routed_text|decision-view"
    ["decision question"]="clawt_decision_question_text|decision-question"
    ["skill proposals"]="clawt_skill_proposal_id_is_valid|skill-proposal-p"
    ["turn rescue offer"]="clawt_rescue_offer_text|rescue-offer"
    ["turn rescue switch"]="clawt_rescue_switch_label|rescue-switch"
    ["deep links"]="clawt_open_target_resolve|open-target"
    ["MCP app links"]="clawt_mcp_app_link_label|app_label"

    # -- per agent, and fleet-wide settings.
    ["failover badge"]="clawt_failover_badge|\"failover\""
    ["virtual display line"]="clawt_display_status_line|display-status"
    ["memory journal"]="clawt_memory_journal_action_label|journal-labels"
    ["wait schedule"]="clawt_wait_schedule_label|wait-schedule"
    ["vault entries"]="clawt_vault_entry_label|vault-entry"
    ["vault grants"]="clawt_vault_grants_with|vault-grants"
    ["sentinel age"]="clawt_sentinel_age_text|sentinel-age"
    ["sentinel kinds"]="clawt_sentinel_kind_label|sentinel-kind"
    ["broker state"]="clawt_broker_state_label|broker-state"
    ["grok job removal"]="clawt_grok_job_remove_question|grok-remove"
    ["routine turned off"]="clawt_routine_turned_off_note|routine-turned-off"
    ["routine failures hint"]="clawt_routine_start_failures_hint|routine_failures_hint"
    ["egress allowlist"]="clawt_egress_allowlist_label|egress_allowlist"

    # -- libclawt's choice lists, offered rather than typed.
    ["schedule choices"]="clawt_schedule_count|\"schedule\""
    ["weekday choices"]="clawt_weekday_count|\"weekday\""
    ["effort choices"]="clawt_gtk_effort_row_new|\"effort\""
    ["resolution choices"]="clawt_resolution_count|\"resolution\""
    ["steer levels"]="clawt_steer_policy_count|steer-policy"
    ["ack-check models"]="clawt_ack_check_model_count|ack-check-model"

    # -- clawtilla 0.53 to 0.80: faces, allowances, federation, the office.
    ["generated face"]="clawt_gtk_face_new|clawtilla-face-string"
    ["face from the daemon"]="clawt_gtk_face_note|color_resolved"
    ["eyes follow the pointer"]="clawt_gtk_face_track|face--look"
    ["face picker"]="clawt_gtk_face_picker_new|clawtilla-face-pick"
    ["face shuffle"]="clawt_gtk_face_picker_shuffle|clawtilla-face-shuffle"
    ["still faces"]="clawt_gtk_faces_set_animate|face-toggle-animate"
    ["team tags on the heading"]="clawt-team-tags|team-tags-label"
    ["allowance meter level"]="clawt_usage_window_level|usage-login"
    ["allowance reset label"]="clawt_usage_window_reset_label|'reset window"
    ["allowance login status"]="clawt_usage_login_status_label|'status view"
    ["allowance read again"]="on_limits_refresh|fleet-limits"
    ["helper badge"]="clawt_ephemeral_badge_for|ephemeral-badge"
    ["reap a helper"]="on_reap_agent|fleet-reap"
    ["team tags field"]="clawt_team_tags_label|settings--read-tags"
    ["federation peer line"]="clawt_fed_peer_summary|\"fed-peer\""
    ["federation health dot"]="clawt-fed-health|'glyph view"
    ["federation tier badge"]="clawt-fed-tier|tier_tone"
    ["federation invite"]="clawt-fed-invite|federation-invite"
    ["federation accept preview"]="federation.invite.inspect|federation.invite.inspect"
    ["federation grant editor"]="clawt-fed-grant-editor|federation-set-field"
    ["federation activity"]="clawt_fed_audit_line|fed-audit"
    ["linked fleet sections"]="clawt-fed-section|federation-draw-fleets"
    ["linked fleet chips"]="clawt_fed_filter_chips|fed-chips"
    ["linked fleet filter"]="clawt_fed_filter_matches|fed-matches"
    ["remote agent presence"]="clawt_fed_agent_presence|fed-agent"
    ["open remote conversation"]="on_fed_agent_pressed|federation-open-agent"
    ["remote chat banner"]="clawt_fed_room_banner|fed-room"
    ["fleet weather"]="clawt_fed_traffic_spark|'spark view"
    ["federation rules editor"]="clawt-fed-rule|federation-rules-save"
    ["office.peers deprecation notice"]="clawt-fed-deprecated|'deprecated status"
    ["message delivery ticks"]="clawt-fed-delivery|fed-delivery"
    ["config change notes"]="clawt_gtk_append_change_note|change-note"
    ["office roster"]="clawt_office_roster_line|office-roster"
    ["office drawn"]="clawt_gtk_office_view_attach|clawtilla-office-view--open"
    ["office on and world"]="on_enabled_changed|office-toggle"
    ["office custodial team"]="on_install_custodians|office-custodians"
    ["open on the office"]="opt_office|defun cmacs-clawtilla-office-view"
    ["spending notes"]="clawt_usage_ledger_notes|'unpriced view"
    ["broker dashboard"]="clawt_broker_status_open_url|'open_url"
    ["broker serve caption"]="clawt_broker_serve_caption|serve_caption"

    # -- the same releases' pages upstream declares no affordance for, and
    #    which would otherwise only show as frame kinds.
    ["agent board"]="clawt_lrg_board_parse|clawtilla-board--model"
    ["board views"]="clawt_lrg_board_view_label|board-views"
    ["board live steps"]="clawt_lrg_board_patch_step|board--on-event"
    ["schedule calendar"]="clawt_lrg_schedule_rows|clawtilla-schedule--draw"
    ["schedule marks"]="clawt_lrg_condition_marks|schedule--marks-on"
    ["condition builder"]="clawt_lrg_condition_payload|condition-payload"
    ["condition as YAML"]="clawt_lrg_condition_document_to_yaml|condition-from-yaml"
    ["condition test"]="clawt_lrg_condition_test_lines|condition-test"
    ["condition history"]="clawt_lrg_condition_history_lines|condition-history"
    ["waiting row"]="clawt_lrg_fleet_waiting_text|\"waiting\""
    ["container use"]="clawt_container_agent_detail|container-detail"
    ["container limits"]="clawt_container_limits_field_placeholder|container-limits"
    ["memory pressure"]="clawt_container_memory_pressure_text|container-pressure"
    ["out of memory"]="clawt_container_oom_notice|container-oom"
    ["agent inboxes"]="inbox.list|inbox.list"
    ["mail server"]="mailserver.status|mailserver.status"

    # -- what doc_org listed under "What is not here" until 0.80.
    ["mention completion"]="clawt_mention_candidates|chat-complete-mention"
    ["drafts"]="clawt_draft_store_set|chat--save-draft"
    ["merged delivery sections"]="clawt_merge_split|merge-split"
    ["view exchange"]="clawt_chat_exchange(|chat-view-exchange"
    ["model fallbacks"]="clawt_model_fallback_list_to_string|agent-fallbacks"
    ["network choice"]="clawt_egress_network_choice_explanation|runtime.network"
    ["confine switch"]="confine_row|runtime.confine"
    ["how a computer starts"]="clawt_computer_start_nth_nick|computer.start"
    ["connector directory mode"]="clawt_tool_directory_mode_nth_nick|tool-directory"
    ["cross-talk summary"]="clawt_crosstalk_summary_nick|crosstalk-summary"
    ["trigger mode"]="clawt_trigger_mode_nth_nick|trigger-mode"
    ["trigger provider"]="clawt_trigger_provider_nth_nick|trigger-provider"
    ["recording source"]="clawt_teach_source_nth_nick|teach-source"

    # -- clawtilla 0.82 and 0.83: named sessions and forks, reactions and
    #    `:shortcode:' entry, best-of, Why?, rehearsals, the VNC viewer.
    #    Mirrors upstream tools/clawt-client-parity.sh's rows for each.
    ["named sessions"]="clawt_gtk_fill_session_menu|chat-session-switch"
    ["session events"]="clawt_gtk_on_session_event|chat--on-session-event"
    ["session last activity"]="session_activity_label|session-activity"
    ["fork from here"]="clawt_gtk_fork_popup|chat-fork"
    ["session lineage"]="clawt_session_lineage_label|\"session-lineage\""
    ["reaction chips"]="reactions_bar_new|chat--insert-reactions"
    ["reaction picker"]="gtk_emoji_chooser_new|chat-react"
    ["shortcode completion"]="fill_emoji_list|chat-complete-emoji"
    ["shortcodes on send"]="clawt_emoji_expand|\"emoji-expand\""
    ["best-of rank"]="\"task.rank\"|\"task.rank\""
    ["best-of pick"]="Accept the pick|Accept the pick"
    ["why on a diff line"]="on_diff_clicked|diff-why"
    ["why hop links"]="on_why_link|why-hop-links"
    ["rehearse a routine"]="on_routine_rehearse|(cons 'routine_id"
    ["rehearse a trigger"]="on_trigger_rehearse|(cons 'trigger_id"
    ["rehearse a task"]="on_task_rehearse|(cons 'task_id"
    ["rehearse an agent"]="clawt_gtk_open_rehearse_form|rehearse-form"
    ["rehearsal held calls"]="highlight_held|rehearsal-held"
    ["vnc viewer"]="clawt_vnc_viewer_launch|vnc-viewer-launch"
    ["routine notify result"]="notify_row|routine-notify"

    # -- up to clawtilla 0.102: Matrix sign-in as the homeserver offers
    #    it, device verification, a Grok bot set up in one step.
    ["matrix sign-in flows"]="on_matrix_flows|settings--matrix-choices"
    ["matrix browser sign-in"]="on_matrix_awaited|settings--matrix-browser"
    ["matrix verification"]="clawt_gtk_matrix_verify_group|settings-matrix-verify"
    ["matrix cross-signing"]="show_recovery_key|settings--show-recovery-key"
    ["matrix recovery key file"]="recovery_key_saved|recovery_key_saved"
    ["grok set up in one step"]="on_setup_bot|clawtilla-grok-setup"

    # -- the rest of 0.84 to 0.102.
    ["confined tools switch"]="clawt_agent_confine_tools_label|agent-confine-tools"
    ["confined tools badge"]="clawt_agent_confine_tools_badge|'badge words"
    ["confined tools reset"]="offer_confine_tools_reset|'reset_note"
    ["refused drafts"]="clawt_refused_drafts_label|\"refused-drafts\""
    ["agent delete its computer"]="clawt_computer_type_delete_label|\"computer-delete\""
    ["waiting dots"]="clawt_roster_ticker_new|fleet--dots-step"
    ["agent row tip"]="clawt_roster_agent_tip|'tip roster"
    ["team roster words"]="clawt_roster_team_text|\"roster-team\""
    ["team members of linked fleets"]="clawt_team_remote_members_label|\"team-remote\""
    ["linked fleet leads"]="clawt_fed_agent_is_lead|'lead more"
    ["linked fleet agent details"]="clawt_fed_agent_details|'details more"
    ["linked fleet tasks"]="clawt_fed_fleet_tasks|\"fed-tasks\""
    ["spend charts"]="clawt_usage_chart_model|defun cmacs-clawtilla-spend-chart--draw "
    ["integration form"]="clawt_integration_fields|settings--integration-form"
    ["integration needs"]="clawt_integration_needs_summary|\"integration-needs\""
    ["large files sent"]="clawt_client_put_attachment|cmacs-clawtilla--file-put"
    ["large files fetched"]="clawt_client_get_attachment|cmacs-clawtilla--file-get"
    ["file to a group room"]="clawt_attachment_room_agent|\"attachment-room-agent\""
    ["verification prompt"]="clawt_verify_prompts_new|cmacs-clawtilla--verify-list"
    ["remote view"]="clawt_view_host_offer_async|cmacs-clawtilla--view-offer"
    ["remote view banner"]="clawt_view_host_get_lease|clawtilla-view-banner"
    ["remote view context line"]="clawt_view_host_context_async|cmacs-clawtilla--view-context"
    ["remote view off everywhere"]="clawt_view_host_withdraw_all|view-off-everywhere"
    ["point and chat"]="clawt_point_session_new|cmacs-clawtilla--point-open"

    # -- up to clawtilla 0.110: calls, what an approval masks, whole
    #    conversations, and a task whose agent is missing.
    ["a call held here"]="clawt_call_phone_pick_up|cmacs-clawtilla--call-open"
    ["call microphone muted here"]="clawt_call_phone_set_muted|cmacs-clawtilla--call-mute"
    ["call camera and screen"]="clawt_call_source_new|cmacs-clawtilla--call-show"
    ["call that is on"]="clawt_call_status_line|\"call-line\""
    ["an agent that rings"]="clawt_call_ring_line|\"ring-line\""
    ["read a call along"]="clawt-call-read|call-read-along"
    ["call captions"]="call.transcript|call--on-transcript"
    ["reveal what is masked"]="clawt_decision_object_can_reveal|clawtilla-decision-reveal"
    ["reveal what is masked, inline"]="clawt_decision_can_reveal|'reveal view"
    ["whole conversation export"]="clawt_history_pages_next|cmacs-clawtilla--history"
    ["a task whose agent is missing"]="missing_note|'missing_note"
    ["retry a failed task"]="clawt_task_json_retryable|\"task-retryable\""
    ["point settings"]="clawt_point_settings_set_key_async|defun cmacs-clawtilla-point-set"
)

#
# The library's choice enumerations.  A client is not allowed to contain
# any of their values as a literal: having a copy of the list is what
# makes a client able to disagree with it.
#
VOCABULARY_FILE="${CLAWT}/src/config/clawt-appearance.c"

banner () {
    printf '\n== %s ==\n' "$1"
}

# ── Layer 1: the daemon's frame kinds ────────────────────────────────
#
# A proxy for "feature", not a definition of one -- a client could name
# a kind and do nothing useful with it.  But every real feature has to
# talk to the daemon to do anything, so a kind one client sends and the
# other never mentions is a capability that exists in one place only.

cat "${CLAWT}"/src/core/clawt-daemon.c "${CLAWT}"/src/core/daemon-*.c 2>/dev/null \
    | grep -o 'kind, "[a-z_.]*"' \
    | sed 's/kind, "//; s/"//' | sort -u > "${work}/daemon"

grep -ohE '"[a-z_]+\.[a-z_.]+"' "${GTK_DIR}"/*.c "${GTK_DIR}"/*.h 2>/dev/null \
    | tr -d '"' | sort -u | comm -12 - "${work}/daemon" > "${work}/gtk"

# The C half counts too: the schedule's frame is named by the model
# compiled into cmacs-clawtilla-models.c, which is where it is asked from,
# and a call is begun beside its microphone in cmacs-clawtilla-call.c.
grep -ohE '"[a-z_]+\.[a-z_.]+"' "${LISP_DIR}"/cmacs-clawtilla*.el \
    "${ROOT}"/cmacs/clawtilla/cmacs-clawtilla-models.c \
    "${ROOT}"/cmacs/clawtilla/cmacs-clawtilla-call.c 2>/dev/null \
    | tr -d '"' | sort -u | comm -12 - "${work}/daemon" > "${work}/cmacs"

comm -23 "${work}/gtk" "${work}/cmacs" > "${work}/missing"

banner "IPC frame kinds"
printf 'daemon serves %s, gtk reaches %s, cmacs reaches %s\n' \
    "$(wc -l < "${work}/daemon")" "$(wc -l < "${work}/gtk")" \
    "$(wc -l < "${work}/cmacs")"

if [[ -s "${work}/missing" ]]
then
    while read -r kind
    do
        if [[ -v MAY_LACK["${kind}"] ]]
        then
            printf '  ok       %-28s (%s)\n' "${kind}" "${MAY_LACK[${kind}]}"
        else
            printf '  MISSING  %s\n' "${kind}"
            failures=$((failures + 1))
        fi
    done < "${work}/missing"
else
    echo "  every kind the GTK client sends is reachable here"
fi

# ── Layer 2: slash commands ──────────────────────────────────────────
#
# Compared because the frame-kind check misses them entirely: /files and
# /agents and /export are all built out of frames both clients already
# send.  A check that only looks at one layer will keep finding nothing
# at the others.

grep -ohE '"/[a-z][a-z-]*"' "${GTK_DIR}"/*.c 2>/dev/null \
    | tr -d '"' | sort -u > "${work}/gtk-cmds"
grep -ohE '"/[a-z][a-z-]*"' "${LISP_DIR}"/cmacs-clawtilla*.el 2>/dev/null \
    | tr -d '"' | sort -u > "${work}/cmacs-cmds"

banner "slash commands"
printf 'gtk answers %s, cmacs answers %s\n' \
    "$(wc -l < "${work}/gtk-cmds")" "$(wc -l < "${work}/cmacs-cmds")"

if comm -23 "${work}/gtk-cmds" "${work}/cmacs-cmds" | grep -q .
then
    comm -23 "${work}/gtk-cmds" "${work}/cmacs-cmds" \
        | sed 's/^/  MISSING  /'
    failures=$((failures + \
        $(comm -23 "${work}/gtk-cmds" "${work}/cmacs-cmds" | wc -l)))
else
    echo "  every slash command the GTK client answers is answered here"
fi

# ── Layer 3: hardcoded vocabulary ────────────────────────────────────
#
# The cause rather than the symptom: a client naming a value the library
# enumerates has a copy of the list, and a copy is what drifts.  The
# values are read out of the library's own table, so a palette added
# there is checked from the moment it exists.

banner "hardcoded vocabulary"

if [[ -f "${VOCABULARY_FILE}" ]]
then
    hardcoded=0

    while read -r value
    do
        [[ -z "${value}" ]] && continue

        if grep -qE "\"${value}\"" "${LISP_DIR}"/cmacs-clawtilla*.el 2>/dev/null
        then
            printf '  HARDCODED  "%s" is enumerated by libclawt\n' "${value}"
            hardcoded=$((hardcoded + 1))
        fi
    done < <(sed -n 's/.*{ *CLAWT_THEME_[A-Z_]*, *"\([a-z-]*\)".*/\1/p' \
                 "${VOCABULARY_FILE}" | sort -u)

    if [[ ${hardcoded} -eq 0 ]]
    then
        echo "  no enumerated value is spelled out in the elisp"
    else
        failures=$((failures + hardcoded))
    fi
else
    echo "  ${VOCABULARY_FILE} not found; skipped"
fi

# ── Layer 4: declared affordances ────────────────────────────────────

banner "declared affordances"
missing_affordance=0

for affordance in "${!AFFORDANCES[@]}"
do
    pair="${AFFORDANCES[${affordance}]}"
    gtk_marker="${pair%%|*}"
    cmacs_marker="${pair##*|}"

    gtk_has=no
    cmacs_has=no

    grep -qrF "${gtk_marker}" "${GTK_DIR}" 2>/dev/null && gtk_has=yes
    grep -qhF "${cmacs_marker}" "${LISP_DIR}"/cmacs-clawtilla*.el 2>/dev/null \
        && cmacs_has=yes

    if [[ "${gtk_has}" == yes && "${cmacs_has}" == no ]]
    then
        printf '  MISSING  %-28s (gtk: %s, cmacs: %s)\n' \
            "${affordance}" "${gtk_marker}" "${cmacs_marker}"
        missing_affordance=$((missing_affordance + 1))
    fi
done

if [[ ${missing_affordance} -eq 0 ]]
then
    printf '  all %s declared affordances present in both\n' \
        "${#AFFORDANCES[@]}"
else
    failures=$((failures + missing_affordance))
fi

# ── Verdict ──────────────────────────────────────────────────────────

banner "verdict"

if [[ ${failures} -eq 0 ]]
then
    echo "clawtilla client parity: OK"
    exit 0
fi

printf 'clawtilla client parity: %s difference(s)\n' "${failures}"
echo
echo "A capability in the GTK client and not in this one is a feature"
echo "somebody will reach for and not find.  Either build it, or add it"
echo "to MAY_LACK in this script with a reason somebody would agree with."
exit 1
