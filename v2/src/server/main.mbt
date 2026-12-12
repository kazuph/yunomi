///|
/// Server context for one file
struct ServerContext {
  file_path : String
  filename : String
  mode : @core.FileMode
  source_text : String // raw content for stdin servers ("" for file servers, which re-read on demand)
  mut port : Int
  mut html_cache : String
  sse_clients : Array[JsValue]
  active_tabs : Array[String]
  active_tab_instances : Map[String, String]
  mut finished : Bool
  mut decision_source_change_pending : Bool
  is_loop : Bool
  notify_pane : String
  notify_ikesu_pane : String
  notify_tmux_pane : String
  notify_room : String
  /// tab_id -> sequence of the close whose notification is still in its grace window
  pending_close_notify : Map[String, Int]
  mut close_notify_seq : Int
  /// Notifications the launching agent never received, kept until a resend
  /// delivers them so the human can see and recover the loss.
  undelivered : Array[UndeliveredNotify]
  /// Bumped on every change so a tab can drop a list older than one it shows.
  mut undelivered_version : Int
}

///|
struct UndeliveredNotify {
  id : String
  message : String
  mut error : String
  at : String
  /// Only the routes that failed; a resend never repeats a delivered route.
  mut herdr_pane : String
  mut ikesu_pane : String
  mut tmux_pane : String
}

///|
/// All active server contexts
let active_servers : Array[ServerContext] = []

///|
/// Encoding override from CLI --encoding / -e flag
let encoding_override : Ref[String] = Ref("")

///|
/// Host address to bind to (default: 127.0.0.1)
let bind_host : Ref[String] = Ref("127.0.0.1")

///|
/// Results collected from submissions
let all_results : Array[@core.ReviewResult] = []

///|
let last_mux_submit_status : Ref[String] = Ref("")

///|
/// Expected total number of files
let expected_count : Ref[Int] = Ref(0)

///|
/// Id of the final verdict notification the agent did not receive. While set,
/// the finished review keeps its process alive so the human can resend it
/// from the page; delivering it, confirming the exit, or closing the last tab
/// ends the process.
let exit_held_id : Ref[String] = Ref("")

///|
/// Undelivered ids are unique across every file of the process, so the held
/// verdict can be found without also naming its file.
let undelivered_seq : Ref[Int] = Ref(0)

///|
/// One grace window for the whole process: each close of any file's tab
/// restarts it, so an earlier close cannot end a review whose other tab is
/// in the middle of a reload.
let held_close_seq : Ref[Int] = Ref(0)

///|
/// Per-process id announced over SSE so reused-port tabs can self-reload
let server_instance_id : Ref[String] = Ref("")

///|
/// Live log file path for real-time comment IPC
let live_log_path : Ref[String] = Ref("")

// ===== Review Loop State =====

///|
let loop_mode : Ref[Bool] = Ref(false)

///|
let notify_pane_arg : Ref[String] = Ref("")

///|
let notify_ikesu_pane_arg : Ref[String] = Ref("")

///|
/// File, round, and exact body of the last submit in loop mode, to recognize
/// the same verdict sent again in the same round.
let last_round_submit : Ref[String] = Ref("")

///|
let notify_tmux_pane_arg : Ref[String] = Ref("")

///|
let notify_room_arg : Ref[String] = Ref("")

///|
/// Grace window between a browser "close" beacon and the notification sent to
/// the launching agent. A reload, back/forward navigation, or address-bar
/// re-entry fires pagehide exactly like a real close and then re-registers the
/// same tab via /session/open within milliseconds; only a close that is not
/// followed by a reopen inside this window is reported.
let close_notify_grace_ms : Int = 1500

///|
fn resolve_notify_room() -> String {
  if notify_room_arg.val.length() > 0 {
    notify_room_arg.val
  } else {
    get_env_var("YUNOMI_NOTIFY_ROOM")
  }
}

///|
let review_mux_mode : Ref[Bool] = Ref(false)

///|
/// Read-only sharing mode. Explicitly enabled only by `yunomi share`.
let share_mode : Ref[Bool] = Ref(false)

///|
/// Current read-only share token for the running share server.
let share_token : Ref[String] = Ref("")

///|
let vim_keys_enabled : Ref[Bool] = Ref(true)

///|
fn resolve_notify_targets(
  herdr_arg : String,
  ikesu_arg : String,
  tmux_arg : String,
  ikesu_env : String,
  herdr_env : String,
  tmux_env : String,
) -> (String, String, String) {
  let explicit = herdr_arg.length() + ikesu_arg.length() + tmux_arg.length() > 0
  if !explicit && ikesu_env.length() > 0 {
    return ("", ikesu_env, "")
  }
  let herdr = if herdr_arg.length() > 0 { herdr_arg } else { herdr_env }
  let tmux = if tmux_arg.length() > 0 {
    tmux_arg
  } else if herdr.length() == 0 {
    tmux_env
  } else {
    ""
  }
  (herdr, ikesu_arg, tmux)
}

///|
fn notify_targets() -> (String, String, String) {
  resolve_notify_targets(
    notify_pane_arg.val,
    notify_ikesu_pane_arg.val,
    notify_tmux_pane_arg.val,
    get_env_var("IKESU_PANE_ID"),
    get_env_var("HERDR_PANE_ID"),
    get_env_var("TMUX_PANE"),
  )
}

///|
fn resolve_notify_pane() -> String {
  notify_targets().0
}

///|
fn resolve_notify_ikesu_pane() -> String {
  notify_targets().1
}

///|
fn resolve_notify_tmux_pane() -> String {
  notify_targets().2
}

///|
fn review_url(ctx : ServerContext) -> String {
  let host = if bind_host.val == "0.0.0.0" {
    "127.0.0.1"
  } else {
    bind_host.val
  }
  "http://\{host}:\{ctx.port}"
}

///|
/// Tell the launching agent that the human resolved a thread, so it does not
/// keep working on it. Uses the same delivery (and undelivered list) as a
/// comment.
fn notify_thread_resolved(
  ctx : ServerContext,
  review_json : String,
  id : String,
) -> Unit {
  let fields = review_comment_notice_fields(review_json, id)
  if fields.length() == 0 {
    return
  }
  let parts : Array[String] = []
  for part in fields.split("\t") {
    parts.push(part.to_string())
  }
  if parts.length() < 5 {
    return
  }
  let text = parts[4:].iter().map(fn(s) { s.to_string() }).collect().join("\t")
  let location = if parts[2] == "round" {
    ctx.filename + " global"
  } else {
    ctx.filename + ":" + parts[0]
  }
  ignore(
    notify_reviewer(
      ctx,
      "[yunomi] resolved " +
      location +
      " id=" +
      id +
      " round=" +
      parts[1] +
      format_notification_quote(parts[3]) +
      "\nthread: " +
      @core.expand_notify_escapes(text) +
      "\nurl=" +
      review_url(ctx),
    ),
  )
}

///|
fn notify_reviewer(ctx : ServerContext, msg : String) -> String {
  deliver_notify(ctx, msg, "[yunomi] notify failed: ")
}

///|
/// Send one notification to the launching agent. A failure is logged as
/// before and also kept in `ctx.undelivered`, which every open tab sees, so
/// the loss is visible and the same message can be resent later.
/// Returns the id the failed notification is kept under, or "" once delivered.
fn deliver_notify(
  ctx : ServerContext,
  msg : String,
  failure_prefix : String,
) -> String {
  let (err, herdr_pane, ikesu_pane, tmux_pane) = send_notify_routes(
    ctx,
    ctx.notify_pane,
    ctx.notify_ikesu_pane,
    ctx.notify_tmux_pane,
    msg,
  )
  if err.length() > 0 {
    console_error(failure_prefix + err)
    undelivered_seq.val += 1
    let id = "n" + undelivered_seq.val.to_string()
    ctx.undelivered.push({
      id,
      message: msg,
      error: err,
      at: iso_now(),
      herdr_pane,
      ikesu_pane,
      tmux_pane,
    })
    broadcast_undelivered(ctx)
    id
  } else {
    ""
  }
}

///|
/// Deliver `msg` to each given route separately and report which ones failed
/// as (error, failed Herdr pane, failed ikesu pane, failed tmux pane). `YUNOMI_NOTIFY_CMD`
/// replaces all routes with one command, so it fails or succeeds as a whole.
fn send_notify_routes(
  ctx : ServerContext,
  herdr_pane : String,
  ikesu_pane : String,
  tmux_pane : String,
  msg : String,
) -> (String, String, String, String) {
  if get_env_var("YUNOMI_NOTIFY_CMD").length() > 0 {
    let err = send_notify_message(
      herdr_pane,
      ikesu_pane,
      tmux_pane,
      ctx.notify_room,
      msg,
    )
    return if err.length() > 0 {
      (err, herdr_pane, ikesu_pane, tmux_pane)
    } else {
      ("", "", "", "")
    }
  }
  let herdr_err = if herdr_pane.length() > 0 {
    send_notify_message(herdr_pane, "", "", ctx.notify_room, msg)
  } else {
    ""
  }
  let ikesu_err = if ikesu_pane.length() > 0 {
    send_notify_message("", ikesu_pane, "", ctx.notify_room, msg)
  } else {
    ""
  }
  let tmux_err = if tmux_pane.length() > 0 {
    send_notify_message("", "", tmux_pane, ctx.notify_room, msg)
  } else {
    ""
  }
  (
    [herdr_err, ikesu_err, tmux_err].filter(fn(e) { e.length() > 0 }).join("; "),
    if herdr_err.length() > 0 {
      herdr_pane
    } else {
      ""
    },
    if ikesu_err.length() > 0 {
      ikesu_pane
    } else {
      ""
    },
    if tmux_err.length() > 0 {
      tmux_pane
    } else {
      ""
    },
  )
}

///|
fn undelivered_json(ctx : ServerContext) -> String {
  let buf = StringBuilder::new()
  buf.write_string("{\"version\":")
  buf.write_string(ctx.undelivered_version.to_string())
  buf.write_string(",\"held\":")
  buf.write_string(
    if !share_mode.val && exit_held_id.val.length() > 0 {
      "true"
    } else {
      "false"
    },
  )
  buf.write_string(",\"items\":[")
  if !share_mode.val {
    for i, item in ctx.undelivered {
      if i > 0 {
        buf.write_char(',')
      }
      let mut summary = ""
      for line in item.message.split("\n") {
        summary = line.to_owned()
        break
      }
      buf.write_string("{\"id\":")
      buf.write_string(json_encode_value(item.id))
      buf.write_string(",\"summary\":")
      buf.write_string(json_encode_value(summary))
      buf.write_string(",\"message\":")
      buf.write_string(json_encode_value(item.message))
      buf.write_string(",\"error\":")
      buf.write_string(json_encode_value(item.error))
      buf.write_string(",\"at\":")
      buf.write_string(json_encode_value(item.at))
      buf.write_char('}')
    }
  }
  buf.write_string("]}")
  buf.to_string()
}

///|
fn broadcast_undelivered(ctx : ServerContext) -> Unit {
  ctx.undelivered_version += 1
  let data = undelivered_json(ctx)
  for client in ctx.sse_clients {
    sse_send(client, "notify-undelivered", data)
  }
}

///|
/// The final verdict did not reach the agent: keep serving the finished
/// review instead of exiting so the page can resend it.
fn hold_exit(ctx : ServerContext, verdict_id : String) -> Unit {
  exit_held_id.val = verdict_id
  console_error(
    "[yunomi] exit held: the agent did not receive the final verdict; resend it or exit from the review page",
  )
  broadcast_undelivered(ctx)
}

///|
/// A held review still owns its locks (a restart must find it running);
/// they go only when the process really ends.
fn finish_held_exit(reason : String) -> Unit {
  cleanup_server_locks()
  exit_process(reason, 0)
}

///|
fn exit_held_delivered() -> Bool {
  if exit_held_id.val.length() == 0 {
    return false
  }
  for ctx in active_servers {
    for item in ctx.undelivered {
      if item.id == exit_held_id.val {
        return false
      }
    }
  }
  true
}

///|
/// A held review whose last tab stays closed past the reload grace window
/// has no one left to resend from, so it exits like a completed review.
fn schedule_held_exit() -> Unit {
  held_close_seq.val += 1
  let seq = held_close_seq.val
  ignore(
    set_timeout(
      fn() {
        if exit_held_id.val.length() > 0 &&
          held_close_seq.val == seq &&
          active_servers.iter().all(fn(srv) { srv.active_tabs.length() == 0 }) {
          finish_held_exit("review tab closed while exit was held")
        }
      },
      close_notify_grace_ms,
    ),
  )
}

///|
/// Resend a kept notification by id. Only stored messages can be resent, so
/// a request can never make yunomi deliver text it did not produce itself.
/// Returns (found, delivered, error).
fn retry_undelivered(ctx : ServerContext, id : String) -> (Bool, Bool, String) {
  let mut index = -1
  for i, item in ctx.undelivered {
    if item.id == id {
      index = i
    }
  }
  if index < 0 {
    return (false, false, "")
  }
  let item = ctx.undelivered[index]
  // The Herdr contract is resolved once per process; a Herdr upgraded since
  // the failure must be looked at again instead of refusing from the cache.
  if herdr_notify_contract.val.has_prefix("unsupported:") {
    herdr_notify_contract.val = ""
  }
  if ikesu_notify_contract.val.has_prefix("unsupported:") {
    ikesu_notify_contract.val = ""
  }
  let (err, herdr_pane, ikesu_pane, tmux_pane) = send_notify_routes(
    ctx,
    item.herdr_pane,
    item.ikesu_pane,
    item.tmux_pane,
    item.message,
  )
  if err.length() > 0 {
    console_error("[yunomi] notify retry failed: " + err)
    item.error = err
    item.herdr_pane = herdr_pane
    item.ikesu_pane = ikesu_pane
    item.tmux_pane = tmux_pane
  } else {
    ignore(ctx.undelivered.remove(index))
  }
  broadcast_undelivered(ctx)
  (true, err.length() == 0, err)
}

///|
fn normalized_decision_for_notify(decision : String, action : String) -> String {
  if decision.length() > 0 {
    decision
  } else if action == "final_approve" {
    "approve"
  } else if action == "final_request_changes" {
    "request_changes"
  } else {
    ""
  }
}

///|
fn normalized_action_for_notify(decision : String, action : String) -> String {
  if action.length() > 0 {
    action
  } else if decision == "approve" {
    "final_approve"
  } else if decision == "request_changes" {
    "final_request_changes"
  } else {
    ""
  }
}

///|
fn verdict_notify_message(
  ctx : ServerContext,
  decision : String,
  action : String,
  comment_count : Int,
  summary : String,
) -> String {
  let normalized_decision = normalized_decision_for_notify(decision, action)
  let normalized_action = normalized_action_for_notify(
    normalized_decision, action,
  )
  let buf = StringBuilder::new()
  buf.write_string("[yunomi] verdict ")
  buf.write_string(ctx.filename)
  if normalized_decision.length() > 0 {
    buf.write_string(" decision=")
    buf.write_string(normalized_decision)
  }
  if normalized_action.length() > 0 {
    buf.write_string(" action=")
    buf.write_string(normalized_action)
  }
  buf.write_string(" comments=")
  buf.write_string(comment_count.to_string())
  // comments=0 does not mean "no feedback" — the human's guidance often
  // lives only in the summary field. Surface it inline (same "human: "
  // shape as the comment/decision notifications) instead of leaving the
  // launching agent to mistake a silent summary for silent approval.
  if summary.length() > 0 {
    buf.write_string("\nhuman: ")
    buf.write_string(@core.expand_notify_escapes(summary))
  } else {
    buf.write_string("\nsummary=(empty)")
  }
  buf.write_string("\nurl=")
  buf.write_string(review_url(ctx))
  buf.to_string()
}

///|
/// Where the full summary/comments text lives, for stdout/log lines that
/// only have room for a one-line pointer (a truncated verdict notify or a
/// terse [YUNOMI_EXIT] line is not enough to act on).
fn review_json_hint(ctx : ServerContext) -> String {
  if ctx.file_path == "<stdin>" {
    "stdin review has no persisted review.json (read the printed YAML instead)"
  } else {
    review_json_path_for_file(ctx.file_path)
  }
}

///|
/// Initialize live log file
fn init_live_log() -> Unit {
  let pid = process_pid()
  let path = path_join(os_tmpdir(), "yunomi-live-\{pid}.jsonl")
  live_log_path.val = path
  write_file_secure(path, "")
  console_error("[YUNOMI_LIVE] \{path}")
}

///|
/// Append a JSONL line to the live log
fn append_live_log(json_line : String) -> Unit {
  if live_log_path.val.length() > 0 {
    try_call_void(fn() {
      fs_append_file_sync(live_log_path.val, json_line + "\n")
    })
  }
}

///|
/// Clean up live log file
fn cleanup_live_log() -> Unit {
  if live_log_path.val.length() > 0 && exists_sync(live_log_path.val) {
    try_call_void(fn() { unlink_sync(live_log_path.val) })
  }
}

///|
fn log_session_event(message : String) -> Unit {
  console_error("[YUNOMI_SESSION] " + message)
}

///|
fn exit_process(reason : String, code : Int) -> Unit {
  // Whatever the launching agent never received leaves with the process, so
  // print it in full: the agent reads this output when yunomi exits.
  for ctx in active_servers {
    for item in ctx.undelivered {
      write_stdout_sync(
        "[yunomi] undelivered notification (the agent did not receive it):\n" +
        item.message +
        "\n",
      )
    }
  }
  console_error("[YUNOMI_EXIT] " + reason + " code=" + code.to_string())
  process_exit(code)
}

///|
/// Cached ui.js content
let ui_js_cache : Ref[String] = Ref("")

///|
/// Load ui.js from build output
fn load_ui_js() -> String {
  if ui_js_cache.val.length() > 0 {
    return ui_js_cache.val
  }
  let script_dir = get_script_dir()
  let ui_path = path_join(script_dir, "../ui/ui.js")
  if exists_sync(ui_path) {
    let content = read_file_sync(ui_path, "utf-8")
    ui_js_cache.val = content
    content
  } else {
    console_error("Warning: ui.js not found at \{ui_path}")
    "// ui.js not found"
  }
}

///|
/// Get lock file directory
fn lock_dir() -> String {
  let override_dir = get_env_var("YUNOMI_LOCK_DIR")
  if override_dir.length() > 0 {
    override_dir
  } else {
    path_join(os_homedir(), ".yunomi/locks")
  }
}

///|
/// Get lock file path for a port
fn lock_path(port : Int) -> String {
  let dir = lock_dir()
  path_join(dir, "\{port}.lock")
}

///|
/// Ensure lock directory exists
fn ensure_lock_dir() -> Unit {
  let dir = lock_dir()
  if !exists_sync(dir) {
    mkdir_sync(dir, mkdir_recursive_opts())
  }
}

///|
/// Check if a port is locked by another process
fn is_port_locked(port : Int) -> Bool {
  let lp = lock_path(port)
  if !exists_sync(lp) {
    return false
  }
  // Read PID from lock file and check if process is alive
  let content = read_file_safe(lp)
  if content.length() == 0 {
    try_call_void(fn() { unlink_sync(lp) })
    return false
  }
  let pid = js_lock_pid(content)
  if pid <= 0 {
    try_call_void(fn() { unlink_sync(lp) })
    return false
  }
  if process_exists(pid) {
    true
  } else {
    // Stale lock: process no longer exists
    try_call_void(fn() { unlink_sync(lp) })
    false
  }
}

///|
/// Write lock file for a port (stores PID)
fn write_lock(port : Int, file_path : String) -> Unit {
  ensure_lock_dir()
  let lp = lock_path(port)
  let resolved_file = if file_path == "<stdin>" {
    file_path
  } else {
    realpath_or_resolve(file_path)
  }
  write_file_sync(
    lp,
    "{\"pid\":\{process_pid()},\"port\":\{port},\"file\":\{json_encode_value(resolved_file)}}",
  )
}

///|
/// Remove lock file for a port
fn remove_lock(port : Int) -> Unit {
  let lp = lock_path(port)
  if exists_sync(lp) {
    try_call_void(fn() { unlink_sync(lp) })
  }
}

///|
/// Return the port of a live server already serving this file.
fn running_port_for_file(file_path : String) -> Int {
  ensure_lock_dir()
  let target = realpath_or_resolve(file_path)
  for entry in readdir_sync(lock_dir()) {
    if !entry.has_suffix(".lock") {
      continue
    }
    let lp = path_join(lock_dir(), entry)
    let content = read_file_safe(lp)
    let locked_file = json_parse_string("file", content)
    if locked_file.length() == 0 || realpath_or_resolve(locked_file) != target {
      continue
    }
    let pid = js_lock_pid(content)
    if pid <= 0 || !process_exists(pid) {
      try_call_void(fn() { unlink_sync(lp) })
      continue
    }
    let locked_port = json_parse_int_field("port", content)
    if locked_port > 0 {
      return locked_port
    }
    // Alive pid with port 0: leave for js_claim_file_lock (same-process
    // "startup in progress" vs other-process hung reclaim).
  }
  0
}

///|
fn claim_file_server(file_path : String) -> (Bool, Int) {
  let running_port = running_port_for_file(file_path)
  if running_port > 0 {
    return (false, running_port)
  }
  let claim = js_claim_file_lock(lock_dir(), realpath_or_resolve(file_path))
  (
    json_parse_string("status", claim) == "claimed",
    json_parse_int_field("port", claim),
  )
}

///|
fn claim_all_file_servers(files : Array[String]) -> Bool {
  let claimed : Array[String] = []
  for file_path in files {
    let claim = claim_file_server(file_path)
    if !claim.0 {
      for owned_file in claimed {
        js_remove_file_lock(lock_dir(), owned_file)
      }
      let existing_location = if claim.1 > 0 {
        " at http://127.0.0.1:\{claim.1}"
      } else {
        " (server startup in progress)"
      }
      console_error(
        "yunomi already serves \{path_basename(file_path)}\{existing_location}",
      )
      return false
    }
    claimed.push(file_path)
  }
  true
}

///|
fn cleanup_server_locks() -> Unit {
  cleanup_live_log()
  for srv in active_servers {
    remove_lock(srv.port)
    if srv.file_path != "<stdin>" {
      js_remove_file_lock(lock_dir(), srv.file_path)
    }
  }
}

///|
fn install_server_signal_cleanup() -> Unit {
  on_process_signal("SIGINT", fn() {
    cleanup_server_locks()
    exit_process("SIGINT", 0)
  })
  on_process_signal("SIGTERM", fn() {
    cleanup_server_locks()
    exit_process("SIGTERM", 0)
  })
}

///|
/// Find first available port starting from base, skipping locked ports
fn find_available_port(base : Int) -> Int {
  let mut port = base
  let mut attempts = 0
  while attempts < max_port_attempts {
    if !is_port_locked(port) {
      return port
    }
    console_log("Port \{port} locked, trying \{port + 1}...")
    port = port + 1
    attempts = attempts + 1
  }
  console_log(
    "All \{max_port_attempts} candidate ports are locked; asking the OS for an ephemeral port",
  )
  0
}

///|
/// Main entry point
fn main {
  let argv = get_argv()
  let args : Array[String] = []
  for i in 2..<argv.length() {
    args.push(argv[i])
  }
  install_server_signal_cleanup()
  if args.length() > 0 && args[0] == "live" && args.length() < 2 {
    console_error("yunomi live: target URL is required")
    print_usage()
    exit_process("live target missing", 1)
  }
  if args.length() >= 2 && args[0] == "live" {
    let mut port = 4989
    let mut no_open = false
    let mut i = 2
    while i < args.length() {
      let arg = args[i]
      if arg == "--port" {
        i = i + 1
        if i < args.length() {
          port = parse_port(args[i])
        }
      } else if arg == "--no-open" {
        no_open = true
      } else if arg == "--no-vim" {
        vim_keys_enabled.val = false
      } else if arg == "--host" {
        i = i + 1
        if i < args.length() {
          bind_host.val = args[i]
        }
      }
      i = i + 1
    }
    server_instance_id.val = gen_instance_id()
    start_live_proxy(
      args[1],
      port,
      bind_host.val,
      no_open,
      server_instance_id.val,
      overlay_attachment_script(),
      open_browser,
      fn(body) {
        let saved = external_review_images(review_json_path_for_cwd(), body)
        persist_external_review(review_json_path_for_cwd(), args[1], saved)
        absolute_external_attachments(saved, path_dirname(review_json_path_for_cwd()))
      },
    )
    return
  }
  if args.length() > 0 {
    if args[0] == "comment" {
      handle_comment_command(args)
      exit_process("comment command", 0)
    } else if args[0] == "status" {
      handle_meta_status(parse_meta_json_flag(args))
      exit_process("status command", 0)
    } else if args[0] == "stats" {
      handle_meta_stats(parse_meta_json_flag(args))
      exit_process("stats command", 0)
    } else if args[0] == "cleanup" {
      handle_meta_cleanup(
        parse_meta_json_flag(args),
        parse_cleanup_older_than(args),
      )
      exit_process("cleanup command", 0)
    } else if args[0] == "init" {
      handle_init_command(args)
      exit_process("init command", 0)
    } else if args[0] == "mcp" {
      run_mcp_server()
      return
    } else if args[0] == "share" {
      handle_share_command(args)
      return
    } else if args[0] == "pull" {
      handle_pr_sync_command("pull", args)
      return
    } else if args[0] == "push" {
      handle_pr_sync_command("push", args)
      return
    } else if args[0] == "install" {
      handle_install_command(args)
      exit_process("install command", 0)
    } else if args[0] == "review" {
      handle_review_command(args)
      return
    }
  }
  let mut port = 4989
  let mut no_open = false
  let mut go_mode = false
  let mut reply_mode = false
  let mut reply_id = ""
  let mut reply_text = ""
  let files : Array[String] = []
  let mut i = 0
  while i < args.length() {
    let arg = args[i]
    if arg == "--help" || arg == "-h" {
      print_usage()
      exit_process("help requested", 0)
    } else if arg == "--skill" {
      print_skill_doc()
      exit_process("skill doc requested", 0)
    } else if arg == "--version" || arg == "-v" {
      let ver = get_package_version()
      console_log("yunomi " + ver + " (moonbit)")
      exit_process("version requested", 0)
    } else if arg == "go" && files.is_empty() {
      go_mode = true
    } else if arg == "reply" && files.is_empty() {
      reply_mode = true
      if i + 2 < args.length() {
        reply_id = args[i + 1]
        reply_text = args[i + 2]
        i = i + 2
      }
    } else if arg == "--loop" {
      loop_mode.val = true
    } else if arg == "--notify-pane" {
      i = i + 1
      if i < args.length() {
        notify_pane_arg.val = args[i]
      }
    } else if arg == "--notify-ikesu-pane" {
      i = i + 1
      if i < args.length() {
        notify_ikesu_pane_arg.val = args[i]
      }
    } else if arg == "--notify-tmux-pane" {
      i = i + 1
      if i < args.length() {
        notify_tmux_pane_arg.val = args[i]
      }
    } else if arg == "--notify-room" {
      i = i + 1
      if i < args.length() {
        notify_room_arg.val = args[i]
      }
    } else if arg == "--port" {
      i = i + 1
      if i < args.length() {
        port = parse_port(args[i])
      }
    } else if arg == "--no-open" {
      no_open = true
    } else if arg == "--no-vim" {
      vim_keys_enabled.val = false
    } else if arg == "--host" {
      i = i + 1
      if i < args.length() {
        bind_host.val = args[i]
      }
    } else if arg == "--encoding" || arg == "-e" {
      i = i + 1
      if i < args.length() {
        encoding_override.val = args[i]
      }
    } else if !arg.has_prefix("-") {
      files.push(arg)
    }
    i = i + 1
  }
  if go_mode {
    handle_go_command(port, no_open)
    return
  }
  if reply_mode {
    handle_reply_command(reply_id, reply_text)
    return
  }
  // Interactive terminal with no files: the reader is almost always an
  // AI agent told "run npx yunomi". Serve the skill document before any
  // server setup so stdout is the pure markdown skill text.
  if files.is_empty() && is_stdin_tty() {
    print_skill_doc()
    exit_process("no args on tty", 0)
  }
  // --notify-room needs the durable mailbox contract; prove it before any
  // server or browser tab exists so a missing contract fails closed here.
  if resolve_notify_room().length() > 0 {
    if resolve_notify_pane().length() == 0 &&
      resolve_notify_ikesu_pane().length() == 0 {
      console_error(
        "[yunomi] --notify-room requires --notify-pane or --notify-ikesu-pane (or their pane environment variables)",
      )
      exit_process("notify-room without herdr or ikesu pane", 1)
    }
    let contracts : Array[String] = []
    if resolve_notify_pane().length() > 0 {
      contracts.push(resolve_herdr_notify_contract(true))
    }
    if resolve_notify_ikesu_pane().length() > 0 {
      contracts.push(resolve_ikesu_notify_contract(true))
    }
    for contract in contracts {
      if contract.has_prefix("unsupported:") {
        console_error(
          "[yunomi] " + contract.substring(start="unsupported:".length()),
        )
        exit_process("notify-room contract unsupported", 1)
      }
    }
  }
  server_instance_id.val = gen_instance_id()
  // Initialize live log for real-time comment IPC
  init_live_log()
  // Pre-load ui.js
  ignore(load_ui_js())
  // No files and stdin is piped: read a diff from stdin
  if files.is_empty() {
    let stdin_content = read_stdin_sync()
    if stdin_content.length() > 0 {
      start_stdin_server(stdin_content, port, no_open)
      return
    }
    // Piped but empty: a confused script — show usage and fail
    print_usage()
    exit_process("empty piped stdin", 1)
  }
  // Enforce media embed discipline before serving anything:
  // [text](media) links hide evidence from the reviewer — refuse and
  // let the caller (usually an AI agent) fix the markdown first.
  enforce_media_discipline(files)
  // Refuse to start a second server for a file that is already being served.
  ensure_lock_dir()
  if !claim_all_file_servers(files) {
    exit_process("same file already served", 2)
  }
  expected_count.val = files.length()
  for idx, file_path in files {
    let current_port = find_available_port(port + idx)
    start_file_server(file_path, current_port, no_open)
  }
}

///|
/// Exit with a fix-it message when markdown files link (instead of embed) media
fn enforce_media_discipline(files : Array[String]) -> Unit {
  let mut violation_total = 0
  for file_path in files {
    let resolved = path_resolve(file_path)
    if !exists_sync(resolved) {
      continue
    }
    if detect_mode(resolved) != @core.FileMode::Markdown {
      continue
    }
    let content = decode_file(resolved, encoding_override.val)
    let violations = @core.find_media_link_violations(content)
    if violations.is_empty() {
      continue
    }
    if violation_total == 0 {
      console_error("yunomi: media embed discipline violation")
    }
    console_error("")
    console_error(resolved)
    for v in violations {
      console_error("  line " + v.line_no.to_string() + ": " + v.snippet)
      console_error("    fix: " + v.fixed)
    }
    violation_total = violation_total + violations.length()
  }
  if violation_total > 0 {
    console_error("")
    console_error(
      "Images and videos must be EMBEDDED with ![alt](path) image syntax, not referenced as [text](path) links.",
    )
    console_error(
      "yunomi renders only embedded media; a plain link hides the evidence from the reviewer.",
    )
    console_error("Fix the lines above, then run yunomi again.")
    exit_process("media embed discipline violation", 1)
  }
}

///|
fn git_result(args : Array[String]) -> (Int, String, String) {
  command_result("git", args)
}

///|
fn command_result(
  command : String,
  args : Array[String],
) -> (Int, String, String) {
  let executable = resolve_command(command)
  if executable.length() == 0 {
    (1, "", command + " command not found")
  } else {
    spawn_sync_result_args(executable, args)
  }
}

///|
fn split_nonempty_lines(text : String) -> Array[String] {
  let out : Array[String] = []
  for line in @core.split_to_lines(text) {
    let trimmed = line.trim().to_owned()
    if trimmed.length() > 0 {
      out.push(trimmed)
    }
  }
  out
}

///|
fn push_unique(values : Array[String], value : String) -> Unit {
  for existing in values {
    if existing == value {
      return
    }
  }
  values.push(value)
}

///|
fn git_stdout_or_empty(args : Array[String]) -> String {
  let result = git_result(args)
  if result.0 == 0 {
    result.1.trim().to_owned()
  } else {
    ""
  }
}

///|
fn default_review_base() -> String {
  let upstream = git_stdout_or_empty([
    "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}",
  ])
  if upstream.length() > 0 {
    upstream
  } else {
    "main"
  }
}

///|
fn paths_from_vcs_output(root : String, output : String) -> Array[String] {
  let files : Array[String] = []
  for file in split_nonempty_lines(output) {
    push_unique(files, path_join(root, file))
  }
  files
}

///|
pub fn sapling_status_paths(output : String) -> Array[String] {
  let files : Array[String] = []
  for line in split_nonempty_lines(output) {
    let chars = line.to_array()
    let mut separator = 0
    while separator < chars.length() && chars[separator] != ' ' {
      separator = separator + 1
    }
    let path = @core.safe_slice(line, separator + 1).trim().to_owned()
    if path.length() > 0 {
      push_unique(files, path)
    }
  }
  files
}

///|
pub fn summary_image_filename(
  review_id : String,
  submit_id : String,
  index : Int,
  ext : String,
) -> String {
  if ext.length() == 0 {
    return ""
  }
  "summary-\{sanitize_branch_name(review_id)}-\{sanitize_branch_name(submit_id)}-\{index}.\{ext}"
}

///|
fn review_git_changed_files(root : String, base_ref : String) -> Array[String] {
  let files : Array[String] = []
  let base = if base_ref.length() > 0 {
    base_ref
  } else {
    default_review_base()
  }
  let committed = git_result([
    "diff",
    "--name-only",
    "--diff-filter=ACMR",
    base + "...HEAD",
  ])
  if committed.0 != 0 {
    let detail = committed.2.trim().to_owned()
    let detail_suffix = if detail.length() > 0 { ": " + detail } else { "" }
    console_error(
      "yunomi review: git diff failed for base '" + base + "'" + detail_suffix,
    )
    exit_process("review diff failed", 1)
  }
  for file in paths_from_vcs_output(root, committed.1) {
    push_unique(files, file)
  }
  let working = git_result(["diff", "--name-only", "--diff-filter=ACMR"])
  if working.0 == 0 {
    for file in paths_from_vcs_output(root, working.1) {
      push_unique(files, file)
    }
  }
  let staged = git_result([
    "diff", "--cached", "--name-only", "--diff-filter=ACMR",
  ])
  if staged.0 == 0 {
    for file in paths_from_vcs_output(root, staged.1) {
      push_unique(files, file)
    }
  }
  files
}

///|
fn review_jj_changed_files(root : String, base_ref : String) -> Array[String] {
  let args : Array[String] = ["diff", "--name-only"]
  if base_ref.length() > 0 {
    args.push("--from")
    args.push(base_ref)
    args.push("--to")
    args.push("@")
  }
  let result = command_result("jj", args)
  if result.0 != 0 {
    let detail = result.2.trim().to_owned()
    let detail_suffix = if detail.length() > 0 { ": " + detail } else { "" }
    console_error("yunomi review: jj diff failed" + detail_suffix)
    exit_process("review jj diff failed", 1)
  }
  paths_from_vcs_output(root, result.1)
}

///|
fn review_sapling_changed_files(
  root : String,
  base_ref : String,
) -> Array[String] {
  let args : Array[String] = ["status", "-ma"]
  if base_ref.length() > 0 {
    args.push("--rev")
    args.push(base_ref)
    args.push("--rev")
    args.push(".")
  }
  let result = command_result("sl", args)
  if result.0 != 0 {
    let detail = result.2.trim().to_owned()
    let detail_suffix = if detail.length() > 0 { ": " + detail } else { "" }
    console_error("yunomi review: Sapling status failed" + detail_suffix)
    exit_process("review sapling status failed", 1)
  }
  let files : Array[String] = []
  for file in sapling_status_paths(result.1) {
    push_unique(files, path_join(root, file))
  }
  files
}

///|
fn review_changed_files(base_ref : String) -> Array[String] {
  let git_root = git_result(["rev-parse", "--show-toplevel"])
  if git_root.0 == 0 {
    return review_git_changed_files(git_root.1.trim().to_owned(), base_ref)
  }
  let jj_root = command_result("jj", ["root"])
  if jj_root.0 == 0 {
    return review_jj_changed_files(jj_root.1.trim().to_owned(), base_ref)
  }
  let sapling_root = command_result("sl", ["root"])
  if sapling_root.0 == 0 {
    return review_sapling_changed_files(
      sapling_root.1.trim().to_owned(),
      base_ref,
    )
  }
  console_error(
    "yunomi review: not a git repository, jj workspace, or Sapling repository",
  )
  exit_process("review not repository", 1)
  []
}

///|
fn handle_review_command(args : Array[String]) -> Unit {
  let mut port = 4989
  let mut no_open = false
  let mut base_ref = ""
  let mut i = 1
  while i < args.length() {
    let arg = args[i]
    if arg == "--port" {
      i = i + 1
      if i < args.length() {
        port = parse_port(args[i])
      }
    } else if arg == "--loop" {
      loop_mode.val = true
    } else if arg == "--no-open" {
      no_open = true
    } else if arg == "--no-vim" {
      vim_keys_enabled.val = false
    } else if arg == "--host" {
      i = i + 1
      if i < args.length() {
        bind_host.val = args[i]
      }
    } else if !arg.has_prefix("-") && base_ref.length() == 0 {
      base_ref = arg
    }
    i = i + 1
  }
  let files = review_changed_files(base_ref)
  if files.is_empty() {
    console_error("yunomi review: no changed files")
    exit_process("review no files", 1)
  }
  enforce_media_discipline(files)
  server_instance_id.val = gen_instance_id()
  init_live_log()
  start_review_mux_server(files, port, no_open)
}

///|
fn print_usage() -> Unit {
  let usage =
    #|Usage: yunomi <file...> [options]
    #|       yunomi review [base-ref] [options]
    #|       yunomi live <http://localhost:port> [options]
    #|       yunomi comment <file:line> <text> [--author <name>]
    #|       yunomi mcp
    #|       yunomi share <file...> [--public] [--port <n>] [--no-open]
    #|       yunomi pull [pr-number|url]
    #|       yunomi push <review-id> <pr-number|url>
    #|       yunomi status [--json]
    #|       yunomi stats [--json]
    #|       yunomi cleanup [--older-than <days>] [--json]
    #|       yunomi init [--template <name>] [--list-templates] [--json]
    #|       yunomi install <agent> [--global|--project] [--list]
    #|
    #|Options:
    #|  --port <n>        Base port (default: 4989)
    #|  --host <addr>     Bind address (default: 127.0.0.1, use 0.0.0.0 for remote)
    #|  --no-open         Don't open browser
    #|  --no-vim          Disable Vim-style review keybindings
    #|  --loop            Keep serving after request_changes; exit only on approve
    #|  --notify-pane id  Send live comments/verdicts to a Herdr agent pane
    #|  --notify-ikesu-pane id  Send live comments/verdicts to an ikesu agent pane
    #|  --notify-tmux-pane id  Send live comments/verdicts to a tmux pane
    #|  --notify-room name  Deliver Herdr/ikesu notifications as durable mail (send --room)
    #|  -e, --encoding <enc>  Force encoding (e.g. shift-jis, euc-jp)
    #|  --skill           Print the skill document for AI agents
    #|  -h, --help        Show help
    #|  -v, --version     Show version
    #|
    #|Supported formats: CSV, TSV, Markdown, Diff, Plain text
    #|Agents: claude, codex, cursor, opencode, cline, gemini
    #|Pipe stdin for diff: git diff | yunomi
    #|Review changed files: yunomi review main
    #|Continue a loop: yunomi go
    #|Reply to a thread: yunomi reply <comment-id> '<text>'
    #|MCP bridge: yunomi mcp
    #|Read-only share URL: yunomi share REPORT.md --public
    #|GitHub PR sync: yunomi pull 123 && yunomi push feature-branch 123
    #|Live review accepts only http://localhost or http://127.0.0.1 targets.
    #|Run with no arguments to print the AI agent skill document.
  console_log(usage)
}

///|
fn handle_pr_sync_command(mode : String, args : Array[String]) -> Unit {
  let mut review_path = review_json_path_for_cwd()
  let mut pr = if args.length() > 1 { args[1] } else { "" }
  if mode == "push" {
    if args.length() < 3 {
      console_error("yunomi push: review-id and PR number or URL are required")
      exit_process("github pr sync arguments missing", 1)
    }
    review_path = review_json_path_for_id(args[1])
    pr = args[2]
    if !exists_sync(review_path) {
      console_error("yunomi push: review-id not found: " + args[1])
      exit_process("github review not found", 1)
    }
  }
  let result = js_github_pr_sync(
    mode,
    review_path,
    process_cwd(),
    pr,
    iso_now(),
  )
  if json_parse_string("ok", result) != "true" {
    let error = json_parse_string("error", result)
    let detail = if error.length() > 0 { error } else { result }
    console_error("yunomi " + mode + ": " + detail)
    exit_process("github pr sync failed", 1)
  }
  console_log("yunomi " + mode + ": " + result)
  exit_process("github pr sync complete", 0)
}

///|
struct CommentTarget {
  file : String
  line : Int
}

///|
fn last_index_of(s : String, target : Char) -> Int {
  let chars = s.to_array()
  let mut found = -1
  for i, ch in chars {
    if ch == target {
      found = i
    }
  }
  found
}

///|
pub fn parse_comment_target(raw : String) -> CommentTarget {
  let sep = last_index_of(raw, ':')
  if sep <= 0 || sep >= raw.length() - 1 {
    console_error("yunomi comment: target must be <file>:<line>")
    exit_process("invalid comment target", 1)
  }
  let file = @core.safe_slice_range(raw, 0, sep)
  let line = @core.parse_int_safe(@core.safe_slice(raw, sep + 1))
  if line <= 0 {
    console_error("yunomi comment: line must be a positive integer")
    exit_process("invalid comment line", 1)
  }
  { file, line }
}

///|
pub fn comment_target_file(raw : String) -> String {
  parse_comment_target(raw).file
}

///|
pub fn comment_target_line(raw : String) -> Int {
  parse_comment_target(raw).line
}

///|
pub fn sanitize_branch_name(branch : String) -> String {
  let buf = StringBuilder::new()
  let chars = branch.to_array()
  for ch in chars {
    match ch {
      '/' | '\\' | ':' | ' ' | '\t' | '\n' => buf.write_char('-')
      _ => buf.write_char(ch)
    }
  }
  let out = buf.to_string()
  if out.length() > 0 {
    out
  } else {
    "detached"
  }
}

///|
fn main_git_stdout(args_json : String) -> String {
  let git = resolve_command("git")
  if git.length() == 0 {
    return ""
  }
  js_trim_string(spawn_sync_stdout(git, args_json))
}

///|
fn repo_root() -> String {
  let root = main_git_stdout("[\"rev-parse\",\"--show-toplevel\"]")
  if root.length() > 0 {
    root
  } else {
    process_cwd()
  }
}

///|
fn current_branch() -> String {
  let branch = main_git_stdout("[\"branch\",\"--show-current\"]")
  if branch.length() > 0 {
    branch
  } else {
    "detached"
  }
}

///|
fn ensure_parent_dir(file_path : String) -> Unit {
  let dir = path_dirname(file_path)
  if dir.length() > 0 && !exists_sync(dir) {
    mkdir_sync(dir, mkdir_recursive_opts())
  }
}

///|
fn review_file_path() -> String {
  review_json_path_for_cwd()
}

///|
fn source_context(
  file_path : String,
  line : Int,
) -> (String, String, String, String) {
  let abs = path_resolve(file_path)
  let content = read_file_safe(abs)
  if content.length() == 0 {
    return ("", "", "", "")
  }
  let lines = @core.split_to_lines(content)
  let idx = line - 1
  let quote = @core.quote_source_line(lines, idx)
  let snippet = comment_snippet(lines, idx)
  let before = comment_context_before(lines, idx)
  let after = comment_context_after(lines, idx)
  (quote, snippet, before, after)
}

///|
fn join_line_window(
  lines : Array[String],
  start : Int,
  end_exclusive : Int,
) -> String {
  let buf = StringBuilder::new()
  let mut i = if start < 0 { 0 } else { start }
  let last = if end_exclusive > lines.length() {
    lines.length()
  } else {
    end_exclusive
  }
  let mut first = true
  while i < last {
    if first {
      first = false
    } else {
      buf.write_char('\n')
    }
    buf.write_string(lines[i])
    i = i + 1
  }
  buf.to_string()
}

///|
fn comment_snippet(lines : Array[String], row : Int) -> String {
  if row < 0 || row >= lines.length() {
    return ""
  }
  join_line_window(lines, row - 3, row + 4)
}

///|
fn comment_context_before(lines : Array[String], row : Int) -> String {
  if row < 0 || row >= lines.length() {
    return ""
  }
  join_line_window(lines, row - 5, row)
}

///|
fn comment_context_after(lines : Array[String], row : Int) -> String {
  if row < 0 || row >= lines.length() {
    return ""
  }
  join_line_window(lines, row + 1, row + 6)
}

///|
fn write_review_comment(
  target : CommentTarget,
  text : String,
  author : String,
) -> String {
  let path = review_file_path()
  ensure_parent_dir(path)
  let existing = read_file_safe(path)
  let ctx = source_context(target.file, target.line)
  let updated = js_update_review_json(
    existing,
    current_branch(),
    target.file,
    target.line,
    text,
    author,
    ctx.1,
    ctx.0,
    ctx.2,
    ctx.3,
    iso_now(),
  )
  write_file_sync(path, updated)
  path
}

///|
fn post_comment_to_running_servers(
  target : CommentTarget,
  text : String,
  author : String,
) -> String {
  let curl = resolve_command("curl")
  if curl.length() == 0 {
    return "curl command not found"
  }
  if !exists_sync(lock_dir()) {
    return "lock directory not found: " + lock_dir()
  }
  let entries = readdir_sync(lock_dir())
  if entries.length() == 0 {
    return "no lock files found in " + lock_dir()
  }
  let target_abs = realpath_or_resolve(target.file)
  let mux_index = review_mux_file_index(
    read_file_safe(review_json_path_for_cwd()),
    review_display_file(target_abs),
  )
  let comment_path = if mux_index >= 0 {
    "/comment?f=" + mux_index.to_string()
  } else {
    "/comment"
  }
  let body = "{\"type\":\"comment\",\"key\":\"cli-\{target.line}\",\"row\":\{target.line},\"col\":0,\"text\":\{json_encode_value(text)},\"author\":\{json_encode_value(author)}}"
  let mut scanned = 0
  let mut candidates = 0
  let mut last_error = ""
  for entry in entries {
    if !entry.contains(".lock") {
      continue
    }
    scanned = scanned + 1
    let lp = path_join(lock_dir(), entry)
    let content = read_file_safe(lp)
    let stored_port = json_parse_int_field("port", content)
    let port = if stored_port > 0 {
      stored_port
    } else {
      let port_s = @core.safe_slice_range(entry, 0, entry.length() - 5)
      @core.parse_int_safe(port_s)
    }
    if port <= 0 {
      last_error = "invalid lock filename: " + entry
      continue
    }
    if content.length() > 0 {
      if !js_lock_matches_file(content, target_abs) {
        continue
      }
      let pid = js_lock_pid(content)
      if pid > 0 && !process_exists(pid) {
        try_call_void(fn() { unlink_sync(lp) })
        continue
      }
    }
    candidates = candidates + 1
    let result = spawn_sync_status_args(curl, [
      "-sS",
      "-f",
      "-X",
      "POST",
      "-H",
      "Content-Type: application/json",
      "--data-binary",
      body,
      "http://127.0.0.1:\{port}" + comment_path,
    ])
    if result.0 == 0 {
      return ""
    }
    let detail = js_trim_string(result.1)
    last_error = if detail.length() > 0 {
      "POST http://127.0.0.1:\{port}" + comment_path + " failed: " + detail
    } else {
      "POST http://127.0.0.1:\{port}" +
      comment_path +
      " failed with exit " +
      result.0.to_string()
    }
  }
  if candidates == 0 {
    if scanned == 0 {
      "no .lock files found in " + lock_dir()
    } else {
      "no running server lock matched " + target_abs
    }
  } else {
    last_error
  }
}

///|
fn handle_comment_command(args : Array[String]) -> Unit {
  if args.length() < 3 {
    console_error("Usage: yunomi comment <file:line> <text> [--author <name>]")
    exit_process("comment usage", 1)
  }
  let target = parse_comment_target(args[1])
  let mut text = args[2]
  let mut author = "cli"
  let mut i = 3
  while i < args.length() {
    if args[i] == "--author" {
      i = i + 1
      if i < args.length() {
        author = args[i]
      }
    } else if text.length() == 0 {
      text = args[i]
    }
    i = i + 1
  }
  let fallback_reason = post_comment_to_running_servers(target, text, author)
  if fallback_reason.length() == 0 {
    console_log("Posted comment to running yunomi server")
    return
  }
  console_error(
    "yunomi comment: falling back to offline review.json: " + fallback_reason,
  )
  let path = write_review_comment(target, text, author)
  console_log("Added comment to " + path)
}

///|
fn skill_file_body() -> String {
  let frontmatter =
    #|---
    #|name: yunomi
    #|description: Serve finished work to the human as a browsable report for review and approval.
    #|---
    #|
  frontmatter + print_skill_doc_text()
}

///|
fn install_base_path(agent : String, global : Bool) -> String {
  let home = os_homedir()
  let cwd = process_cwd()
  match agent {
    "claude" =>
      if global {
        path_join(path_join(home, ".claude"), "skills")
      } else {
        path_join(path_join(cwd, ".claude"), "skills")
      }
    "codex" =>
      if global {
        path_join(path_join(home, ".agents"), "skills")
      } else {
        path_join(path_join(cwd, ".agents"), "skills")
      }
    "cursor" =>
      if global {
        path_join(path_join(home, ".cursor"), "skills")
      } else {
        path_join(path_join(cwd, ".cursor"), "skills")
      }
    "opencode" =>
      if global {
        path_join(path_join(home, ".config"), path_join("opencode", "skills"))
      } else {
        path_join(path_join(cwd, ".opencode"), "skills")
      }
    "cline" =>
      if global {
        path_join(path_join(home, ".cline"), "rules")
      } else {
        path_join(path_join(cwd, ".cline"), "rules")
      }
    "gemini" =>
      if global {
        path_join(path_join(home, ".gemini"), "skills")
      } else {
        path_join(path_join(cwd, ".gemini"), "skills")
      }
    _ => ""
  }
}

///|
pub fn install_target_path(agent : String, global : Bool) -> String {
  let base = install_base_path(agent, global)
  if base.length() == 0 {
    return ""
  }
  match agent {
    "claude" | "codex" | "cursor" | "gemini" =>
      path_join(path_join(base, "yunomi"), "SKILL.md")
    "opencode" | "cline" => path_join(base, "yunomi.md")
    _ => ""
  }
}

///|
fn is_supported_agent(agent : String) -> Bool {
  agent == "claude" ||
  agent == "codex" ||
  agent == "cursor" ||
  agent == "opencode" ||
  agent == "cline" ||
  agent == "gemini"
}

///|
fn print_install_list(global : Bool) -> Unit {
  let agents = ["claude", "codex", "cursor", "opencode", "cline", "gemini"]
  for agent in agents {
    console_log(agent + " -> " + install_target_path(agent, global))
  }
}

///|
fn backup_existing(path : String) -> Unit {
  if exists_sync(path) {
    write_file_sync(path + ".bak", read_file_safe(path))
  }
}

///|
fn handle_install_command(args : Array[String]) -> Unit {
  let mut global = true
  let mut list = false
  let mut agent = ""
  let mut i = 1
  while i < args.length() {
    let arg = args[i]
    if arg == "--global" {
      global = true
    } else if arg == "--project" {
      global = false
    } else if arg == "--list" {
      list = true
    } else if !arg.has_prefix("-") {
      agent = arg
    }
    i = i + 1
  }
  if list {
    print_install_list(global)
    return
  }
  if !is_supported_agent(agent) {
    console_error(
      "Usage: yunomi install <claude|codex|cursor|opencode|cline|gemini> [--global|--project] [--list]",
    )
    exit_process("install usage", 1)
  }
  let target = install_target_path(agent, global)
  ensure_parent_dir(target)
  backup_existing(target)
  write_file_sync(target, skill_file_body())
  console_log("Installed yunomi skill for " + agent + " at " + target)
}

///| The instant skill: everything an AI agent needs to serve work for

///| human approval. Printed when yunomi runs with no arguments on a TTY,

///|
/// so "just tell your AI to run npx yunomi" is the entire onboarding.
fn print_skill_doc_text() -> String {
  let doc =
    #|# yunomi 🍵 — skill document for AI agents
    #|
    #|You are reading this because you ran `yunomi` with no arguments.
    #|yunomi (湯のみ, the Japanese teacup) is how you serve finished work to
    #|your human for approval — brewed as a report, set down in front of
    #|them like a cup of tea, with a quiet "douzo" (here you go).
    #|Read this once and you know the whole protocol. At the end, offer to
    #|install it permanently.
    #|
    #|## The idea
    #|
    #|Humans do not review diffs line by line anymore. They review the work:
    #|intent, changes, and proof. You write a report; yunomi opens it in the
    #|human's browser; the human reads, comments, and decides; yunomi writes
    #|`.yunomi/reviews/<branch>/review.json` and still prints the compatible
    #|stdout YAML verdict. You read the review file and act.
    #|Never show raw code diffs when a report would do.
    #|
    #|## The approval loop (follow exactly)
    #|
    #|1. Finish the work: implement, test, and collect evidence
    #|   (screenshots, test output, logs, screen recordings).
    #|2. Write REPORT.md (rules below).
    #|3. Resolve and validate the notification route at runtime. Prefer ikesu, then Herdr;
    #|   otherwise use the current tmux pane. `HERDR_PANE_ID` is the
    #|   authoritative pane identity on every Herdr (upstream exports `p_N`,
    #|   the kazuph fork accepts `p_N`, `pN`, and `%N`); `herdr pane current`
    #|   is a fork-only fallback for shells that lost the variable:
    #|
    #|   ```bash
    #|   PANE_ID="$(printenv IKESU_PANE_ID || true)"
    #|   if [ -z "$PANE_ID" ] && command -v ikesu >/dev/null 2>&1; then
    #|     if PANE_ID="$(ikesu pane current 2>/dev/null | jq -er '.result.pane.pane_id')"; then :; else PANE_ID=""; fi
    #|   fi
    #|   if [ -n "$PANE_ID" ]; then
    #|     ikesu pane get "$PANE_ID" >/dev/null 2>&1 || exit 1
    #|     YUNOMI_ROUTE=ikesu
    #|   else
    #|     PANE_ID="$(printenv HERDR_PANE_ID || true)"
    #|     if [ -z "$PANE_ID" ] && command -v herdr >/dev/null 2>&1; then
    #|       if PANE_ID="$(herdr pane current 2>/dev/null | jq -er '.result.pane.pane_id')"; then :; else PANE_ID=""; fi
    #|     fi
    #|     if [ -n "$PANE_ID" ]; then
    #|       herdr pane get "$PANE_ID" >/dev/null 2>&1 || exit 1
    #|       YUNOMI_ROUTE=herdr
    #|     elif [ -n "$(printenv TMUX || true)" ] && [ -n "$(printenv TMUX_PANE || true)" ]; then
    #|       TMUX_PANE_ID="$(printenv TMUX_PANE)"
    #|       test "$(tmux display-message -p -t "$TMUX_PANE_ID" '#{pane_id}')" = "$TMUX_PANE_ID" || exit 1
    #|       YUNOMI_ROUTE=tmux
    #|     else
    #|       echo "no proven yunomi notification route" >&2
    #|       exit 1
    #|     fi
    #|   fi
    #|   ```
    #|
    #|   If `YUNOMI_ROUTE=ikesu`, Codex must use:
    #|
    #|   ```bash
    #|   ikesu run --label yunomi --cwd /absolute/path/to/repo -- \
    #|     npx yunomi REPORT.md --loop --notify-ikesu-pane "$PANE_ID"
    #|   ```
    #|
    #|   For Claude Code on ikesu, use `run_in_background: true` with
    #|   `npx yunomi REPORT.md --loop --notify-ikesu-pane "$PANE_ID"`.
    #|   Codex reads `ikesu log <job>` after its job completes; Claude Code
    #|   reads the output of that Bash background task after it completes.
    #|
    #|   If `YUNOMI_ROUTE=herdr`, Codex must use `herdr run` so both live
    #|   input and process completion return to the launching pane:
    #|
    #|   ```bash
    #|   herdr run --label yunomi --cwd /absolute/path/to/repo -- \
    #|     npx yunomi REPORT.md --loop --notify-pane "$PANE_ID"
    #|   ```
    #|
    #|   If `YUNOMI_ROUTE=herdr`, Claude Code must run this command with
    #|   `run_in_background: true`:
    #|
    #|   ```bash
    #|   npx yunomi REPORT.md --loop --notify-pane "$PANE_ID"
    #|   ```
    #|
    #|   If `YUNOMI_ROUTE=tmux`, run this child command with the runtime's
    #|   managed background facility instead:
    #|
    #|   ```bash
    #|   npx yunomi REPORT.md --loop --notify-tmux-pane "$TMUX_PANE_ID"
    #|   ```
    #|
    #|   Never start a writable review without a proven notification route,
    #|   with a guessed pane, or after route validation fails. Fail closed
    #|   instead. Do not run `open` after launch; yunomi opens the browser itself.
    #|
    #|   `--notify-ikesu-pane` is ikesu-only, `--notify-pane` is Herdr-only,
    #|   and `--notify-tmux-pane` is tmux-only.
    #|   Yunomi validates the exact target and uses the selected runtime's own
    #|   command to submit each comment, verdict, decision, and close event.
    #|   On ikesu use `ikesu agent prompt <pane> <text>`; with `--notify-room`
    #|   use `ikesu send <pane> <text> --room R`. No older-version fallback.
    #|   With no explicit pane arguments, `IKESU_PANE_ID` selects only ikesu,
    #|   suppressing inherited Herdr/tmux targets. Explicit arguments do not
    #|   add an implicit ikesu target; legacy Herdr/tmux environment rules remain.
    #|   Room startup checks every selected Herdr/ikesu mailbox contract.
    #|   `YUNOMI_NOTIFY_CMD` overrides every delivery route once per event.
    #|   On Herdr the common contract is `herdr agent prompt <pane> <text>`
    #|   (upstream 0.7.5+ and kazuph fork 0.2.5+). Add `--notify-room <room>` only on
    #|   a Herdr that exposes the durable mailbox `herdr send <to> <text> --room`;
    #|   yunomi then queues every event as mail instead of typing into the
    #|   pane, and refuses to start if that contract is missing.
    #|   A browser reload or navigation is not a close: yunomi waits 1.5 s and
    #|   only reports `tab closed` when the tab did not re-register.
    #|   A notification the agent cannot take (upstream Herdr refuses with
    #|   `agent_blocked` while you wait at an approval dialog, or
    #|   `agent_not_ready` when you are not the pane's foreground process)
    #|   stays in the human's undelivered counter for resend; any still
    #|   undelivered when yunomi exits is printed in full to its output.
    #|   If the final verdict itself is refused, yunomi keeps running after
    #|   the human submits and exits once the human resends it (you then
    #|   receive it as usual) or exits without delivering.
    #|   Fail closed if delivery is unproven.
    #|   `yunomi share` is the explicit read-only exception.
    #|4. If the human submits `request_changes`, the server stays alive.
    #|   Read `.yunomi/reviews/<branch>/review.json`, fix every unresolved
    #|   thread, update REPORT.md, then run:
    #|
    #|   ```bash
    #|   npx yunomi go
    #|   ```
    #|
    #|5. The browser updates to the next round at the same URL, showing the
    #|   previous submitted REPORT.md versus the current REPORT.md diff.
    #|   Comments remain unresolved until the human clicks Resolve.
    #|6. When yunomi sends a live line comment or sidebar conversation through
    #|   the proven notification route, act on it immediately. Reply to the
    #|   exact `c-...` or `r-...` thread id without resolving it yourself:
    #|
    #|   ```bash
    #|   npx yunomi reply c-2-3 'Fixed the Japanese error message wording.'
    #|   ```
    #|
    #|   Do not leave the review UI saying "No implementation reply yet" /
    #|   "実装側の応答はまだありません" after you have acted on a comment.
    #|
    #|   Save the file; yunomi hot-reloads the browser. Wait for the human
    #|   to click Resolve, comment again, approve, or reject. Keep the
    #|   process alive until approval/rejection completes.
    #|7. Do not ask for or claim approval while unresolved comments remain:
    #|   yunomi blocks `approve` until every thread is resolved. Repeat
    #|   fix -> `yunomi go` until the human approves.
    #|8. Only after `decision: approve`: commit, push, publish, or report
    #|   completion.
    #|
    #|## v3 review commands
    #|
    #|- `yunomi review [base-ref]` reviews changed files from Git, Jujutsu,
    #|  or Sapling in one multi-file session.
    #|- `yunomi share <files>` stays on loopback. Add `--public` explicitly
    #|  only when the human asked for a public read-only URL.
    #|- `yunomi pull <pr>` imports GitHub review comments. Use
    #|  `yunomi push <review-id> <pr>` to send one selected review back.
    #|- `yunomi status`, `stats`, `cleanup`, and `init --template <name>`
    #|  manage durable review sessions and report templates.
    #|- `yunomi mcp` starts the stdio MCP bridge registered by `.mcp.json`.
    #|
    #|## REPORT.md rules
    #|
    #|- Open with the original request: 1-3 lines stating what the human
    #|  asked for. A report that doesn't say what it answers is worthless.
    #|- Structure as WHY (problem/motivation) → HOW (approach, alternatives
    #|  considered) → WHAT (files, functions, concrete changes).
    #|- EMBED all evidence: images and videos must use `![alt](path)`.
    #|  A bare `[text](path)` link to media makes yunomi refuse to start
    #|  (exit 1) and print the lines to fix — fix them and rerun.
    #|- Mermaid code blocks render as interactive diagrams. Raw inline
    #|  HTML/SVG does NOT render — save diagrams as .svg files and embed
    #|  them as images.
    #|- Put any question for the human right next to the facts needed to
    #|  answer it, so they can decide without reading the whole document.
    #|- For AskUserQ-style decisions, write choices as task items like
    #|  `- [ ] Use OAuth`. When the human checks one, yunomi notifies you
    #|  immediately and rewrites `[ ]` to `[x]` in the source. After receiving
    #|  that notification, replace the hearing item with `- ✅️ Use OAuth`
    #|  (the decided wording). Do not leave accepted decisions as `- [ ]`.
    #|
    #|## Decision checkboxes（人間に判断させるチェックボックス）
    #|
    #|Write `- [ ] A choice or confirmation` in REPORT.md and yunomi renders
    #|it as a checkbox the human can press, with the same direct checklist
    #|feel as Linear. Use one decision per line at a granularity the human can
    #|answer, for example `- [ ] Proceed with A` or `- [ ] Proceed with B`.
    #|
    #|The instant the human presses it, yunomi (a) rewrites the source
    #|Markdown in place as `- [x]` or `- [ ]`, (b) notifies the launching AI
    #|agent through ikesu `agent prompt` (or `ikesu send --room`), or
    #|through the installed Herdr's `agent prompt` contract (or
    #|`herdr send --room` when `--notify-room` is set), or through
    #|`tmux send-keys`, and (c) records the decision
    #|in `.yunomi/reviews/<branch>/review.json`. This is useful for a binary
    #|or multiple-choice direction, implementation agreement, and a pre-release
    #|checklist without waiting for Submit.
    #|
    #|```text
    #|[yunomi] decision REPORT.md:5 checked=true
    #|> - [x] Use OAuth
    #|url=http://127.0.0.1:5599
    #|```
    #|
    #|Comment notifications use the same multi-line form:
    #|
    #|```text
    #|[yunomi] comment REPORT.md:12 id=c-probe round=2
    #|> The source line the human pointed at
    #|human: The explanation needs evidence.
    #|url=http://127.0.0.1:5599
    #|```
    #|
    #|Do not trust the line number alone: use the quoted source line to
    #|re-identify the target before changing it.
    #|
    #|When the human resolves a thread, stop working on it. The `thread:` line
    #|is the comment that opened it:
    #|
    #|```text
    #|[yunomi] resolved REPORT.md:12 id=c-probe round=2
    #|> The source line the human pointed at
    #|thread: The explanation needs evidence.
    #|url=http://127.0.0.1:5599
    #|```
    #|
    #|After a request-changes verdict, the same verdict sent again in that round
    #|is ignored; a different one replaces it. Run `npx yunomi go` after fixing.
    #|
    #|Submit (verdict) notifications carry the summary the same way.
    #|`comments=0` does not mean "no feedback" — read the `human:` line:
    #|
    #|```text
    #|[yunomi] verdict REPORT.md decision=request_changes action=final_request_changes comments=0
    #|human: Fix the Japanese wording in section 2 and rerun the build.
    #|url=http://127.0.0.1:5599
    #|```
    #|
    #|An empty summary is marked explicitly instead of silently omitted:
    #|
    #|```text
    #|[yunomi] verdict REPORT.md decision=approve action=final_approve comments=0
    #|summary=(empty)
    #|url=http://127.0.0.1:5599
    #|```
    #|
    #|`--loop` also prints a one-line pointer on stdout the moment
    #|`request_changes` lands, naming the exact next command and where the
    #|full text lives if the notification above was truncated by your
    #|delivery channel:
    #|
    #|```text
    #|[yunomi] request_changes received; full summary/comments: .yunomi/reviews/<branch>/review.json (if launched via `herdr run`, read `herdr job log <job>` first; via `ikesu run`, read `ikesu log <job>` first); next: fix the review items, then run `npx yunomi go`
    #|```
    #|
    #|## Verdict schema (stdout YAML, printed when the human submits)
    #|
    #|```yaml
    #|action: final_approve | final_request_changes
    #|file: REPORT.md
    #|mode: markdown
    #|comments:           # may be empty
    #|  - file: REPORT.md
    #|    row: 12         # line/row the comment is anchored to
    #|    col: 0
    #|    end_row: 12
    #|    end_col: 0
    #|    quote: the source line the human pointed at
    #|    text: the human's comment
    #|    value: the line content it refers to
    #|    snippet: the target plus nearby source lines
    #|    context_before: the five preceding source lines
    #|    context_after: the five following source lines
    #|    selector: ''    # populated by live/static HTML review
    #|    bounds: ''      # populated by live/static HTML review
    #|    element_text: ''
    #|    attachments: []
    #|summary: overall feedback from the human
    #|decision: approve | request_changes
    #|```
    #|
    #|Treat `review.json` as the durable source of truth and stdout YAML as
    #|the compatibility channel. In `--loop`, `request_changes` does not end
    #|the process; `approve` exits 0. An early nonzero exit means yunomi
    #|refused to start or `yunomi go` could not find the active review.
    #|
    #|## review.json v1
    #|
    #|The durable review file lives at:
    #|
    #|```text
    #|.yunomi/reviews/<branch-sanitized>/review.json
    #|```
    #|
    #|It contains:
    #|
    #|```json
    #|{
    #|  "version": 1,
    #|  "branch": "feature/x",
    #|  "files": ["REPORT.md"],
    #|  "rounds": [
    #|    { "round": 1, "started_at": "ISO8601", "submitted_at": "ISO8601|null",
    #|      "decision": "approve|request_changes|null", "summary": "string" }
    #|  ],
    #|  "comments": [
    #|    { "id": "c-<round>-<seq>", "file": "REPORT.md", "line": 42, "round": 1,
    #|      "quote": "the source line", "text": "string", "author": "human|agent|cli",
    #|      "status": "unresolved|resolved",
    #|      "replies": [ { "author": "agent", "round": 2, "text": "string",
    #|                     "attachments": ["./comment-attachments/file.png"] } ],
    #|      "anchor": { "snippet": "string", "context_before": "string", "context_after": "string" } }
    #|  ]
    #|}
    #|```
    #|
    #|## CLI reference
    #|
    #|```bash
    #|yunomi <file...> --loop --notify-pane <proven-herdr-pane-id> [--notify-room <room>] [--port n] [--host addr] [--no-open] [-e encoding]
    #|yunomi <file...> --loop --notify-ikesu-pane <proven-ikesu-pane-id> [--notify-room <room>]
    #|yunomi <file...> --loop --notify-tmux-pane <proven-tmux-pane-id>
    #|yunomi go              # start the next round for this branch
    #|yunomi reply <comment-id> '<text>'  # add an agent reply to a thread
    #|yunomi comment <file:line> <text> [--author <name>]
    #|yunomi install <agent> [--global|--project] [--list]
    #|yunomi share <file...> # explicit read-only exception
    #|git diff | yunomi --loop --notify-pane <proven-herdr-pane-id>
    #|yunomi --skill         # print this document again
    #|```
    #|
    #|Formats: Markdown, CSV, TSV, unified diff, plain text.
    #|Multiple files open on consecutive ports and are reviewed together.
    #|
    #|## Install this skill permanently (do this now)
    #|
    #|Ask your human ONE yes/no question using your question mechanism
    #|(e.g. AskUserQuestion): "Install yunomi as a permanent skill, so I
    #|always serve my work for your approval this way? 🍵"
    #|
    #|If yes, write this entire document (everything you just read) to the
    #|location your runtime loads skills from, prepending this frontmatter:
    #|
    #|```markdown
    #|---
    #|name: yunomi
    #|description: >-
    #|  Serve finished work to the human as a browsable report for interactive
    #|  review and approval. Writable reviews must use --loop and a
    #|  runtime-validated notification route. Fail closed when neither ikesu, Herdr nor
    #|  a validated tmux pane is proven. yunomi share is the read-only exception.
    #|---
    #|```
    #|
    #|- Claude Code:  ~/.claude/skills/yunomi/SKILL.md
    #|- Codex/agents: ~/.agents/skills/yunomi/SKILL.md
    #|- Project-local alternative: .claude/skills/yunomi/SKILL.md
    #|
    #|On ikesu, use `ikesu run --label yunomi --cwd /absolute/path/to/repo -- npx yunomi REPORT.md --loop --notify-ikesu-pane "$PANE_ID"`.
    #|On Herdr, use `npx yunomi REPORT.md --loop --notify-pane "$PANE_ID"`
    #|after resolving and validating a Herdr pane. In pure tmux, use `--loop`
    #|with `--notify-tmux-pane "$TMUX_PANE_ID"` after validating that pane.
    #|Use `npx yunomi go` after each fix round.
  doc
}

///|
fn print_skill_doc() -> Unit {
  console_log(print_skill_doc_text())
}

///|
fn parse_port(s : String) -> Int {
  let mut n = 0
  let chars = s.to_array()
  for ch in chars {
    if ch >= '0' && ch <= '9' {
      n = n * 10 + (ch.to_int() - '0'.to_int())
    }
  }
  if n == 0 {
    4989
  } else {
    n
  }
}

///|
/// Detect encoding from buffer: BOM → UTF-8 validate → heuristic
fn detect_encoding(buf : JsValue) -> String {
  let len = buffer_length(buf)
  if len == 0 {
    return "utf-8"
  }
  // BOM check
  if len >= 3 &&
    buffer_at(buf, 0) == 0xEF &&
    buffer_at(buf, 1) == 0xBB &&
    buffer_at(buf, 2) == 0xBF {
    return "utf-8"
  }
  if len >= 2 && buffer_at(buf, 0) == 0xFF && buffer_at(buf, 1) == 0xFE {
    return "utf-16le"
  }
  if len >= 2 && buffer_at(buf, 0) == 0xFE && buffer_at(buf, 1) == 0xFF {
    return "utf-16be"
  }
  // Try UTF-8 validation
  let mut i = 0
  let mut is_utf8 = true
  let check_limit = if len < 4096 { len } else { 4096 }
  while i < check_limit {
    let b = buffer_at(buf, i)
    if b < 0x80 {
      i = i + 1
      continue
    }
    // Multi-byte UTF-8
    let expected = if b >= 0xF0 {
      4
    } else if b >= 0xE0 {
      3
    } else if b >= 0xC0 {
      2
    } else {
      0
    }
    if expected == 0 {
      is_utf8 = false
      break
    }
    if i + expected > check_limit {
      break
    }
    let mut valid = true
    for j in 1..<expected {
      let cb = buffer_at(buf, i + j)
      if cb < 0x80 || cb >= 0xC0 {
        valid = false
        break
      }
    }
    if !valid {
      is_utf8 = false
      break
    }
    i = i + expected
    continue
  }
  if is_utf8 {
    return "utf-8"
  }
  // Heuristic: Shift-JIS vs EUC-JP
  let mut sjis_score = 0
  let mut euc_score = 0
  i = 0
  while i < check_limit - 1 {
    let b1 = buffer_at(buf, i)
    let b2 = buffer_at(buf, i + 1)
    // Shift-JIS: lead byte 0x81-0x9F or 0xE0-0xFC, trail 0x40-0x7E or 0x80-0xFC
    if (b1 >= 0x81 && b1 <= 0x9F) || (b1 >= 0xE0 && b1 <= 0xFC) {
      if (b2 >= 0x40 && b2 <= 0x7E) || (b2 >= 0x80 && b2 <= 0xFC) {
        sjis_score = sjis_score + 1
        i = i + 2
        continue
      }
    }
    // EUC-JP: lead byte 0xA1-0xFE, trail 0xA1-0xFE
    if b1 >= 0xA1 && b1 <= 0xFE && b2 >= 0xA1 && b2 <= 0xFE {
      euc_score = euc_score + 1
      i = i + 2
      continue
    }
    i = i + 1
  }
  if sjis_score > euc_score && sjis_score > 0 {
    return "shift-jis"
  }
  if euc_score > sjis_score && euc_score > 0 {
    return "euc-jp"
  }
  "utf-8"
}

///|
/// Decode file with optional encoding override
fn decode_file(path : String, override_enc : String) -> String {
  let buf = read_file_buffer(path)
  let encoding = if override_enc.length() > 0 {
    override_enc
  } else {
    detect_encoding(buf)
  }
  if encoding != "utf-8" {
    console_log("Detected encoding: \{encoding}")
  }
  decode_buffer(buf, encoding)
}

///|
fn detect_mode(file_path : String) -> @core.FileMode {
  let ext = path_extname(file_path)
  let ext_lower = if ext.has_prefix(".") {
    @core.safe_slice(ext, 1).to_lower()
  } else {
    ext.to_lower()
  }
  @core.FileMode::from_extension(ext_lower)
}

///|
/// Browser tab title: "<project>/<filename>" so parallel reviews are distinguishable.
///  The project is the nearest ancestor directory containing .git; falls back to
///  the file's parent directory name.
fn compute_tab_title(file_path : String, filename : String) -> String {
  if file_path.length() == 0 || file_path == "<stdin>" {
    return filename
  }
  let mut dir = path_dirname(file_path)
  let mut depth = 0
  while depth < 16 {
    if exists_sync(path_join(dir, ".git")) {
      let rel = path_relative(dir, path_resolve(file_path))
      if rel.length() > 0 && !rel.has_prefix("..") {
        return path_basename(dir) + "/" + rel
      }
      return path_basename(dir) + "/" + filename
    }
    let parent = path_dirname(dir)
    if parent == dir {
      break
    }
    dir = parent
    depth = depth + 1
  }
  let parent_name = path_basename(path_dirname(file_path))
  if parent_name.length() > 0 && parent_name != "/" {
    parent_name + "/" + filename
  } else {
    filename
  }
}

///|
fn load_and_build_html(ctx : ServerContext) -> String {
  let content = decode_file(ctx.file_path, encoding_override.val)
  let tab_title = compute_tab_title(ctx.file_path, ctx.filename)
  let app_version = get_package_version()
  let html = match ctx.mode {
    @core.FileMode::Csv | @core.FileMode::Tsv => {
      let delimiter = if ctx.mode == @core.FileMode::Tsv { '\t' } else { ',' }
      let flat = @core.parse_csv(content, delimiter)
      let data = @core.csv_data_from_flat(flat)
      @core.build_csv_html(
        data,
        ctx.filename,
        ctx.port,
        tab_title~,
        server_instance_id=server_instance_id.val,
        mode=ctx.mode.to_string(),
        app_version~,
      )
    }
    @core.FileMode::Diff => {
      let data = @core.parse_diff(content)
      @core.build_diff_html(
        data,
        ctx.filename,
        ctx.port,
        tab_title~,
        server_instance_id=server_instance_id.val,
        app_version~,
      )
    }
    @core.FileMode::Markdown => {
      let md = @core.parse_markdown(content)
      @core.build_markdown_html(
        md,
        ctx.filename,
        ctx.port,
        file_path=ctx.file_path,
        tab_title~,
        server_instance_id=server_instance_id.val,
        app_version~,
      )
    }
    @core.FileMode::Html => {
      let lines = @core.split_to_lines(content)
      @core.build_text_html(
        lines,
        ctx.filename,
        ctx.port,
        tab_title~,
        server_instance_id=server_instance_id.val,
        app_version~,
      )
    }
    @core.FileMode::Text => {
      let lines = @core.split_to_lines(content)
      @core.build_text_html(
        lines,
        ctx.filename,
        ctx.port,
        tab_title~,
        server_instance_id=server_instance_id.val,
        app_version~,
      )
    }
  }
  let with_switcher = inject_review_file_switcher(ctx, html)
  let with_storage_scope = inject_storage_scope(with_switcher, ctx.file_path)
  let with_request_context = inject_request_context(with_storage_scope, ctx)
  let with_vim_config = inject_vim_key_config(with_request_context)
  if share_mode.val {
    inject_share_readonly_ui(with_vim_config)
  } else {
    with_vim_config
  }
}

///|
fn inject_storage_scope(html : String, file_path : String) -> String {
  js_inject_before_body_end(
    html,
    "<script>window.__YUNOMI_STORAGE_SCOPE__=\"" +
    @core.escape_js_string(file_path) +
    "\";</script>",
  )
}

///|
fn inject_request_context(html : String, ctx : ServerContext) -> String {
  if !review_mux_mode.val {
    return html
  }
  let idx = context_index(ctx)
  let with_context = js_inject_before_body_end(
    html,
    "<script>window.__YUNOMI_REQUEST_CONTEXT__=\"?f=" +
    idx.to_string() +
    "\";window.__YUNOMI_REVIEW_GENERATION__=" +
    current_review_round(ctx.file_path).to_string() +
    ";</script>",
  )
  rewrite_mux_static_urls(with_context, idx)
}

///|
fn inject_vim_key_config(html : String) -> String {
  if vim_keys_enabled.val {
    html
  } else {
    js_inject_before_body_end(
      html, "<script>window.__YUNOMI_VIM_KEYS_DISABLED__=true;</script>",
    )
  }
}

///|
fn inject_share_readonly_ui(html : String) -> String {
  let fragment = "<style>.share-readonly-banner{display:block;padding:8px 14px;border-bottom:1px solid var(--border);background:var(--accent-soft);color:var(--accent-strong);font-size:13px;font-weight:700}.share-readonly-banner span{color:var(--muted);font-weight:500;margin-left:8px}.submit-exit-btn,#pill-comments,.yunomi-inline-comment,.yunomi-comment-button,.comment-list,#submit-modal,#recovery-modal{display:none!important}.has-comment{cursor:default!important}</style><div class=\"share-readonly-banner\">Read-only share<span>Comments and submit actions are disabled.</span></div><script>window.__YUNOMI_SHARE_READONLY__=true;</script>"
  js_inject_before_body_end(html, fragment)
}

///|
fn context_index(ctx : ServerContext) -> Int {
  for i, candidate in active_servers {
    if candidate.file_path == ctx.file_path {
      return i
    }
  }
  0
}

///|
fn mux_review_files() -> Array[String] {
  let files : Array[String] = []
  for ctx in active_servers {
    files.push(review_display_file(ctx.file_path))
  }
  files
}

///|
fn replace_mux_result(result : @core.ReviewResult) -> Unit {
  let mut index = -1
  for i, previous in all_results {
    if previous.file == result.file {
      index = i
      break
    }
  }
  if index >= 0 {
    ignore(all_results.remove(index))
  }
  all_results.push(result)
}

///|
fn ordered_mux_results() -> Array[@core.ReviewResult] {
  let ordered : Array[@core.ReviewResult] = []
  for file in mux_review_files() {
    for result in all_results {
      if result.file == file {
        ordered.push(result)
      }
    }
  }
  ordered
}

///|
fn mux_thread_is_owned(ctx : ServerContext, id : String) -> Bool {
  if !review_mux_mode.val || ctx.file_path == "<stdin>" {
    return true
  }
  let review_json = read_file_safe(review_json_path_for_file(ctx.file_path))
  review_comment_is_round(review_json, id) ||
  review_comment_mux_index(review_json, id) == context_index(ctx)
}

///|
fn inject_review_file_switcher(ctx : ServerContext, html : String) -> String {
  if !review_mux_mode.val || active_servers.length() <= 1 {
    return html
  }
  let active_idx = context_index(ctx)
  let nav = StringBuilder::new()
  nav.write_string(
    "<nav id=\"review-file-switcher\" class=\"review-file-switcher\" aria-label=\"Review files\"><span class=\"review-file-switcher-label\">Review files</span><div class=\"review-file-switcher-tabs\">",
  )
  for i, candidate in active_servers {
    let cls = if i == active_idx { " class=\"active\"" } else { "" }
    nav.write_string("<a")
    nav.write_string(cls)
    nav.write_string(" href=\"/?f=")
    nav.write_string(i.to_string())
    if share_mode.val && share_token.val.length() > 0 {
      nav.write_string("&share=")
      nav.write_string(share_token.val)
    }
    nav.write_string("\">")
    nav.write_string((i + 1).to_string())
    nav.write_string(". ")
    nav.write_string(@core.escape_html(candidate.filename))
    nav.write_string("</a>")
  }
  nav.write_string("</div></nav>")
  js_inject_before_body_end(html, nav.to_string())
}

///|
fn start_stdin_server(content : String, port : Int, no_open : Bool) -> Unit {
  let data = @core.parse_diff(content)
  let html = @core.build_diff_html(
    data,
    "stdin",
    port,
    app_version=get_package_version(),
  )
  let ctx : ServerContext = {
    file_path: "<stdin>",
    filename: "stdin",
    mode: @core.FileMode::Diff,
    source_text: content,
    port,
    html_cache: html,
    sse_clients: [],
    active_tabs: [],
    active_tab_instances: {},
    finished: false,
    decision_source_change_pending: false,
    is_loop: loop_mode.val,
    notify_pane: resolve_notify_pane(),
    notify_ikesu_pane: resolve_notify_ikesu_pane(),
    notify_tmux_pane: resolve_notify_tmux_pane(),
    notify_room: resolve_notify_room(),
    pending_close_notify: {},
    close_notify_seq: 0,
    undelivered: [],
    undelivered_version: 0,
  }
  active_servers.push(ctx)
  expected_count.val = 1
  start_http_server(ctx, no_open)
}

///|
fn start_file_server(file_path : String, port : Int, no_open : Bool) -> Unit {
  let ctx = create_file_context(file_path, port)
  if ctx.mode == @core.FileMode::Html {
    active_servers.push(ctx)
    start_html_preview_server(
      ctx.file_path,
      ctx.port,
      bind_host.val,
      no_open,
      server_instance_id.val,
      overlay_attachment_script(),
      max_port_attempts,
      open_browser,
      fn(bound_port) {
        ctx.port = bound_port
        write_lock(bound_port, ctx.file_path)
        js_update_file_lock(lock_dir(), ctx.file_path, bound_port)
        write_review_server(ctx.file_path, bound_port, ctx.notify_pane)
      },
      fn(bound_port) {
        remove_lock(bound_port)
        js_remove_file_lock(lock_dir(), ctx.file_path)
      },
      fn(body) {
        let saved = external_review_images(review_json_path_for_file(ctx.file_path), body)
        persist_external_review(
          review_json_path_for_file(ctx.file_path),
          review_display_file(ctx.file_path),
          saved,
        )
        absolute_external_attachments(saved, path_dirname(review_json_path_for_file(ctx.file_path)))
      },
    )
    return
  }
  ctx.html_cache = load_and_build_html(ctx)
  ensure_review_state(ctx.file_path)
  active_servers.push(ctx)
  watch_review_file(ctx)
  start_http_server(ctx, no_open)
}

///|
fn create_file_context(file_path : String, port : Int) -> ServerContext {
  let resolved = path_resolve(file_path)
  {
    file_path: resolved,
    filename: path_basename(resolved),
    mode: detect_mode(resolved),
    source_text: "",
    port,
    html_cache: "",
    sse_clients: [],
    active_tabs: [],
    active_tab_instances: {},
    finished: false,
    decision_source_change_pending: false,
    is_loop: loop_mode.val,
    notify_pane: resolve_notify_pane(),
    notify_ikesu_pane: resolve_notify_ikesu_pane(),
    notify_tmux_pane: resolve_notify_tmux_pane(),
    notify_room: resolve_notify_room(),
    pending_close_notify: {},
    close_notify_seq: 0,
    undelivered: [],
    undelivered_version: 0,
  }
}

///|
fn watch_review_file(ctx : ServerContext) -> Unit {
  if ctx.file_path != "<stdin>" {
    let clients = ctx.sse_clients
    let previous_signature = Ref(file_content_signature(ctx.file_path))
    ignore(
      watch_file(ctx.file_path, fn(_curr, _prev) {
        let current_signature = file_content_signature(ctx.file_path)
        if current_signature == previous_signature.val {
          return
        }
        previous_signature.val = current_signature
        ctx.html_cache = load_and_build_html(ctx)
        if ctx.decision_source_change_pending {
          ctx.decision_source_change_pending = false
          return
        }
        log_session_event("reload source=file-watch file=\{ctx.filename}")
        for client in clients {
          sse_send(client, "reload", "")
        }
      }),
    )
    let signal_path = review_signal_path_for_file(ctx.file_path)
    write_file_secure(signal_path, "")
    let previous_signal_signature = Ref(file_content_signature(signal_path))
    ignore(
      watch_file(signal_path, fn(_curr, _prev) {
        let current_signal_signature = file_content_signature(signal_path)
        if current_signal_signature == previous_signal_signature.val {
          return
        }
        previous_signal_signature.val = current_signal_signature
        handle_go_signal(ctx)
      }),
    )
  }
}

///|
fn refresh_review_mux_html() -> Unit {
  for ctx in active_servers {
    ctx.html_cache = load_and_build_html(ctx)
  }
}

///|
fn watch_share_file(ctx : ServerContext) -> Unit {
  if ctx.file_path != "<stdin>" {
    let clients = ctx.sse_clients
    let previous_signature = Ref(file_content_signature(ctx.file_path))
    ignore(
      watch_file(ctx.file_path, fn(_curr, _prev) {
        let current_signature = file_content_signature(ctx.file_path)
        if current_signature == previous_signature.val {
          return
        }
        previous_signature.val = current_signature
        ctx.html_cache = load_and_build_html(ctx)
        if ctx.decision_source_change_pending {
          ctx.decision_source_change_pending = false
          return
        }
        log_session_event("reload source=share-file-watch file=\{ctx.filename}")
        for client in clients {
          sse_send(client, "reload", "")
        }
      }),
    )
  }
}

///|
fn start_share_server(
  files : Array[String],
  port : Int,
  no_open : Bool,
) -> Unit {
  if files.is_empty() {
    console_error("yunomi share: file path is required")
    print_usage()
    exit_process("share file missing", 1)
  }
  share_mode.val = true
  review_mux_mode.val = files.length() > 1
  expected_count.val = files.length()
  ensure_lock_dir()
  if !claim_all_file_servers(files) {
    exit_process("same file already served", 2)
  }
  let actual_port = find_available_port(port)
  let token = create_share_token(
    FixedArray::from_array(files),
    bind_host.val,
    actual_port,
  )
  share_token.val = token
  for file_path in files {
    let ctx = create_file_context(file_path, actual_port)
    active_servers.push(ctx)
  }
  refresh_review_mux_html()
  for ctx in active_servers {
    watch_share_file(ctx)
  }
  start_http_server(active_servers[0], no_open)
}

///|
fn handle_share_command(args : Array[String]) -> Unit {
  let mut port = 4989
  let mut no_open = false
  let mut revoke_token = ""
  let mut public_share = false
  let files : Array[String] = []
  let mut i = 1
  while i < args.length() {
    let arg = args[i]
    if arg == "--port" {
      i = i + 1
      if i < args.length() {
        port = parse_port(args[i])
      }
    } else if arg == "--no-open" {
      no_open = true
    } else if arg == "--no-vim" {
      vim_keys_enabled.val = false
    } else if arg == "--public" {
      public_share = true
      bind_host.val = "0.0.0.0"
    } else if arg == "--revoke" {
      i = i + 1
      if i < args.length() {
        revoke_token = args[i]
      }
    } else if arg == "--host" {
      i = i + 1
      if i < args.length() {
        bind_host.val = args[i]
      }
    } else if arg == "--encoding" || arg == "-e" {
      i = i + 1
      if i < args.length() {
        encoding_override.val = args[i]
      }
    } else if !arg.has_prefix("-") {
      files.push(arg)
    }
    i = i + 1
  }
  if !public_share &&
    bind_host.val != "127.0.0.1" &&
    bind_host.val != "localhost" {
    console_error("yunomi share: non-loopback binding requires --public")
    exit_process("share public flag required", 1)
  }
  if revoke_token.length() > 0 {
    if revoke_share_token(revoke_token) {
      console_log("yunomi share revoked \{revoke_token}")
      exit_process("share revoked", 0)
    } else {
      console_error("yunomi share: token not found")
      exit_process("share revoke failed", 1)
    }
  }
  server_instance_id.val = gen_instance_id()
  start_share_server(files, port, no_open)
}

///|
fn start_review_mux_server(
  files : Array[String],
  port : Int,
  no_open : Bool,
) -> Unit {
  review_mux_mode.val = true
  expected_count.val = files.length()
  ensure_lock_dir()
  if !claim_all_file_servers(files) {
    exit_process("same file already served", 2)
  }
  let actual_port = find_available_port(port)
  let review_files : Array[String] = []
  for file_path in files {
    review_files.push(review_display_file(path_resolve(file_path)))
  }
  bind_review_mux_session(files)
  if !files.is_empty() {
    register_review_mux_files(path_resolve(files[0]), review_files)
  }
  for file_path in files {
    let ctx = create_file_context(file_path, actual_port)
    ensure_review_state(ctx.file_path)
    active_servers.push(ctx)
  }
  refresh_review_mux_html()
  for ctx in active_servers {
    watch_review_file(ctx)
  }
  start_http_server(active_servers[0], no_open)
}

///|
fn handle_go_command(port : Int, no_open : Bool) -> Unit {
  let review_path = review_json_path_for_cwd()
  if !exists_sync(review_path) {
    console_error("yunomi go: no review.json found for this review session")
    exit_process("go missing review", 1)
  }
  let server_path = review_server_path_for_cwd()
  if exists_sync(server_path) {
    let server_json = read_file_safe(server_path)
    let pid = json_parse_int_field("pid", server_json)
    if pid > 0 && process_exists(pid) {
      write_file_secure(review_signal_path_for_cwd(), iso_now())
      console_log("yunomi go: notified running review server")
      exit_process("go notified", 0)
    }
  }
  let review_json = read_file_safe(review_path)
  let files = Array::from_fixed_array(json_parse_review_files(review_json))
  let first_file = if files.length() > 0 { files[0] } else { "" }
  if first_file.length() == 0 {
    console_error("yunomi go: review.json has no files")
    exit_process("go missing file", 1)
  }
  let file_path = path_resolve(first_file)
  loop_mode.val = true
  if files.length() > 1 {
    bind_review_mux_session(files)
    if !advance_review_mux_round(file_path, current_review_round(file_path)) {
      console_error(
        "yunomi go: latest round is not a completed request-changes round",
      )
      exit_process("go unavailable", 1)
    }
    start_review_mux_server(files, port, no_open)
  } else {
    start_next_review_round(file_path)
    expected_count.val = 1
    start_file_server(file_path, port, no_open)
  }
}

///|
fn post_reply_to_server(port : Int, path : String, body : String) -> String {
  let script = "const http=require('node:http');const port=Number(process.argv[1]);const path=process.argv[2];const body=process.argv[3];const req=http.request({hostname:'127.0.0.1',port,path,method:'POST',headers:{'Content-Type':'application/json','Content-Length':Buffer.byteLength(body)}},res=>{let data='';res.on('data',c=>data+=c);res.on('end',()=>{if(res.statusCode!==200){console.error(data);process.exit(1)}})});req.on('error',e=>{console.error(e.message);process.exit(1)});req.write(body);req.end();"
  spawn_sync_status(process_exec_path(), [
    "-e",
    script,
    port.to_string(),
    path,
    body,
  ])
}

///|
fn handle_reply_command(id : String, text : String) -> Unit {
  if id.length() == 0 || text.length() == 0 {
    console_error("yunomi reply: usage: yunomi reply <comment-id> '<text>'")
    exit_process("reply usage", 1)
  }
  let body = "{\"id\":" +
    json_encode_value(id) +
    ",\"text\":" +
    json_encode_value(text) +
    ",\"author\":\"agent\"}"
  let review_dir = resolve_cwd_review_dir(id)
  let review_path = path_join(review_dir, "review.json")
  if !exists_sync(review_path) {
    console_error("yunomi reply: no review.json found for this review session")
    exit_process("reply missing review", 1)
  }
  if !review_comment_is_replyable(read_file_safe(review_path), id) {
    console_error("yunomi reply: thread is resolved or does not exist: " + id)
    exit_process("reply unavailable", 1)
  }
  let server_path = path_join(review_dir, "server.json")
  if exists_sync(server_path) {
    let server_json = read_file_safe(server_path)
    let pid = json_parse_int_field("pid", server_json)
    let server_port = json_parse_int_field("port", server_json)
    if pid > 0 && server_port > 0 && process_exists(pid) {
      let mux_index = review_comment_mux_index(read_file_safe(review_path), id)
      let path = if mux_index >= 0 {
        "/reply-comment?f=" + mux_index.to_string()
      } else {
        "/reply-comment"
      }
      let err = post_reply_to_server(server_port, path, body)
      if err.length() == 0 {
        console_log("yunomi reply: notified running review server")
        exit_process("reply notified", 0)
      }
      console_error(
        "yunomi reply: server POST failed, writing review.json directly: " + err,
      )
    } else {
      console_error(
        "yunomi reply: server metadata is stale; writing review.json directly",
      )
    }
  } else {
    console_error(
      "yunomi reply: no running server metadata; writing review.json directly",
    )
  }
  reply_review_comment_cwd(id, text, "agent")
  console_log("yunomi reply: wrote review.json")
  exit_process("reply wrote review", 0)
}

///|
fn handle_go_signal(ctx : ServerContext) -> Unit {
  if ctx.file_path == "<stdin>" {
    return
  }
  if review_mux_mode.val {
    if !advance_review_mux_round(
        ctx.file_path,
        current_review_round(ctx.file_path),
      ) {
      return
    }
    all_results.clear()
    refresh_review_mux_html()
    for mux_ctx in active_servers {
      mux_ctx.finished = false
      for client in mux_ctx.sse_clients {
        sse_send(
          client,
          "round",
          review_state_response(mux_ctx.file_path, true),
        )
      }
    }
    return
  }
  start_next_review_round(ctx.file_path)
  ctx.finished = false
  ctx.html_cache = load_and_build_html(ctx)
  for client in ctx.sse_clients {
    sse_send(client, "round", review_state_response(ctx.file_path, true))
  }
}

///|
/// History constants
let history_max : Int = 50

///|
/// Get history directory path
fn history_dir() -> String {
  path_join(os_homedir(), ".yunomi/history")
}

///|
/// Ensure history directory exists
fn ensure_history_dir() -> Unit {
  let dir = history_dir()
  if !exists_sync(dir) {
    mkdir_sync(dir, mkdir_recursive_opts())
    chmod_sync(dir, 448) // 0o700
  }
}

///|
/// Get history file path for a given file
fn history_path(file_path : String) -> String {
  let hash = crypto_sha256(path_resolve(file_path))
  path_join(history_dir(), hash + ".json")
}

///|
/// Load history from file
fn load_history(file_path : String) -> String {
  let hp = history_path(file_path)
  if !exists_sync(hp) {
    return "[]"
  }
  let data = read_file_safe(hp)
  if data.length() == 0 {
    "[]"
  } else {
    data
  }
}

///|
/// Save history entry (with trim to history_max)
fn save_history(file_path : String, entry_json : String) -> Unit {
  ensure_history_dir()
  let hp = history_path(file_path)
  let existing = read_file_safe(hp)
  let new_data = if existing.length() > 2 {
    "[" + entry_json + "," + @core.safe_slice(existing, 1)
  } else {
    "[" + entry_json + "]"
  }
  let trimmed = trim_json_array(new_data, history_max)
  write_file_secure(hp, trimmed)
  if exists_sync(hp) {
    chmod_sync(hp, 384) // 0o600
  }
}

///|
/// Trim a JSON array to at most max_entries objects
fn trim_json_array(json : String, max_entries : Int) -> String {
  let chars = json.to_array()
  let len = chars.length()
  let mut depth = 0
  let mut count = 0
  let mut cut_pos = -1
  let mut i = 0
  while i < len {
    match chars[i] {
      '{' => depth = depth + 1
      '}' => {
        depth = depth - 1
        if depth == 0 {
          count = count + 1
          if count == max_entries {
            cut_pos = i + 1
            break
          }
        }
      }
      _ => ()
    }
    i = i + 1
  }
  if cut_pos > 0 && count >= max_entries {
    @core.safe_slice_range(json, 0, cut_pos) + "]"
  } else {
    json
  }
}

///|
/// Find first occurrence of char in string, -1 if not found
fn index_of(s : String, target : Char) -> Int {
  let chars = s.to_array()
  for i, ch in chars {
    if ch == target {
      return i
    }
  }
  -1
}

///|
/// Max port retry attempts
let max_port_attempts : Int = 50

///|
fn start_http_server(ctx : ServerContext, no_open : Bool) -> Unit {
  try_listen(ctx, ctx.port, 0, no_open)
}

///|
fn is_index_url(url : String) -> Bool {
  url == "/" ||
  url == "/index.html" ||
  url.has_prefix("/?") ||
  url.has_prefix("/index.html?")
}

///|
fn selected_context(ctx : ServerContext, url : String) -> ServerContext {
  if !review_mux_mode.val {
    return ctx
  }
  let target = mux_static_target(url, active_servers.length())
  if target.length() == 2 {
    return active_servers[@core.parse_int_safe(target[0])]
  }
  let idx = mux_context_index(url, active_servers.length())
  if idx >= 0 {
    active_servers[idx]
  } else {
    ctx
  }
}

///|
fn try_listen(
  ctx : ServerContext,
  port : Int,
  attempt : Int,
  no_open : Bool,
) -> Unit {
  if attempt >= max_port_attempts && port != 0 {
    console_log(
      "All \{max_port_attempts} candidate ports are busy; asking the OS for an ephemeral port",
    )
    try_listen(ctx, 0, attempt, no_open)
    return
  }
  let server = create_server(fn(req, res) {
    request_cache_start()
    handle_request(ctx, req, res)
    request_cache_end()
  })
  server_on_error(server, fn(err) {
    if error_code(err) == "EADDRINUSE" && port != 0 {
      console_log("Port \{port} in use, trying \{port + 1}...")
      try_listen(ctx, port + 1, attempt + 1, no_open)
    } else {
      console_error("Server error")
      cleanup_server_locks()
      exit_process("server error", 1)
    }
  })
  let host = bind_host.val
  server_listen(server, port, host, fn() {
    let bound_port = server_bound_port(server)
    ctx.port = bound_port
    if review_mux_mode.val {
      for active_ctx in active_servers {
        active_ctx.port = bound_port
      }
    }
    write_lock(bound_port, ctx.file_path)
    if review_mux_mode.val {
      for active_ctx in active_servers {
        js_update_file_lock(lock_dir(), active_ctx.file_path, bound_port)
        if !share_mode.val {
          write_review_server(
            active_ctx.file_path,
            bound_port,
            active_ctx.notify_pane,
          )
        }
      }
    } else if ctx.file_path != "<stdin>" {
      js_update_file_lock(lock_dir(), ctx.file_path, bound_port)
      if !share_mode.val {
        write_review_server(ctx.file_path, bound_port, ctx.notify_pane)
      }
    }
    let display_host = if host == "0.0.0.0" { "127.0.0.1" } else { host }
    let url = "http://\{display_host}:\{bound_port}"
    if share_mode.val {
      update_share_token_port(share_token.val, bound_port)
      console_log(
        "yunomi share token \{share_token.val} expires in 24h at \{url}/?share=\{share_token.val}",
      )
      console_log("yunomi sharing \{ctx.filename} read-only at \{url}")
    } else {
      console_log("yunomi serving \{ctx.filename} at \{url}")
    }
    if !no_open {
      let open_url = if share_mode.val && share_token.val.length() > 0 {
        "\{url}/?share=\{share_token.val}"
      } else {
        url
      }
      open_browser(open_url)
    }
    // Only the successfully bound server owns the SSE heartbeat. Failed
    // EADDRINUSE candidates must not leave retry-count background timers.
    ignore(
      set_interval(
        fn() {
          let audiences = if review_mux_mode.val {
            active_servers
          } else {
            [ctx]
          }
          for audience in audiences {
            for client in audience.sse_clients {
              sse_send(client, "ping", "")
            }
          }
        },
        25000,
      ),
    )
  })
}

///|
fn save_conversation_image(
  ctx : ServerContext,
  id : String,
  image : String,
) -> String {
  if ctx.file_path == "<stdin>" || image.length() == 0 {
    return ""
  }
  let ext = extract_base64_ext(image)
  let review_path = review_json_path_for_file(ctx.file_path)
  let attachment_name = safe_attachment_name_component(id) +
    "-reply-" +
    (review_comment_reply_count(read_file_safe(review_path), id) + 1).to_string() +
    "." +
    ext
  save_comment_image(ctx, attachment_name, image)
}

///|
fn save_comment_image(ctx : ServerContext, attachment_name : String, image : String) -> String {
  save_review_image(review_dir_for_file(ctx.file_path), attachment_name, image)
}

///|
fn save_review_image(review_dir : String, attachment_name : String, image : String) -> String {
  let ext = extract_base64_ext(image)
  let attachment_dir = path_join(
    review_dir,
    "comment-attachments",
  )
  if ext.length() > 0 &&
    base64_to_named_file(image, attachment_dir, attachment_name).length() > 0 {
    "./comment-attachments/" + attachment_name
  } else {
    ""
  }
}

///|
fn handle_request(ctx : ServerContext, req : JsValue, res : JsValue) -> Unit {
  let http_method = req_method(req)
  let url = req_url(req)
  let path = url_path(url)
  let mux_static = mux_static_target(url, active_servers.length())
  if review_mux_mode.val {
    let is_global = path == "/ui.js" || path == "/healthz"
    let is_mux_static = path.has_prefix("/_yunomi/mux/")
    if is_global && !mux_global_route_is_valid(url) {
      res_write_head(res, 400, "text/plain")
      res_end(res, "Invalid mux context")
      return
    }
    if is_mux_static && mux_static.length() != 2 {
      res_write_head(res, 400, "text/plain")
      res_end(res, "Invalid mux context")
      return
    }
    if !is_global &&
      !is_mux_static &&
      mux_context_index(url, active_servers.length()) < 0 {
      res_write_head(res, 400, "text/plain")
      res_end(res, "Invalid mux context")
      return
    }
  }
  let ctx = selected_context(ctx, url)
  let static_url = if mux_static.length() == 2 {
    "/" + mux_static[1]
  } else {
    url
  }
  let share_query_token = parse_query_param(url, "share")
  let share_authorized = !share_mode.val ||
    (
      share_token.val.length() > 0 &&
      (
        share_query_token == share_token.val ||
        req_cookie_value(req, "yunomi_share") == share_token.val
      )
    )
  if share_mode.val &&
    (http_method == "GET" || http_method == "HEAD") &&
    url != "/healthz" &&
    !share_authorized {
    res_write_head(res, 403, "text/plain; charset=utf-8")
    res_end(res, "invalid or missing share token")
  } else if http_method == "GET" && is_index_url(url) {
    if share_mode.val && share_query_token == share_token.val {
      res_set_header(
        res,
        "Set-Cookie",
        "yunomi_share=\{share_token.val}; HttpOnly; SameSite=Strict; Path=/",
      )
    }
    res_write_head(res, 200, "text/html; charset=utf-8")
    res_end(res, ctx.html_cache)
  } else if http_method == "GET" && path == "/ui.js" {
    res_set_header(res, "Cache-Control", "no-store, no-cache, must-revalidate")
    res_write_head(res, 200, "application/javascript; charset=utf-8")
    res_end(res, load_ui_js())
  } else if http_method == "GET" && path == "/healthz" {
    res_write_head(res, 200, "application/json")
    res_end(res, "{\"ok\":true}")
  } else if http_method == "GET" && path == "/sse" {
    setup_sse(res)
    ctx.sse_clients.push(res)
    // Announce this server's identity: a tab reconnecting after a
    // restart sees a different id and reloads itself
    sse_send(res, "hello", server_instance_id.val)
    on_close(req, fn() { remove_sse_client(ctx, res) })
  } else if http_method == "GET" && path == "/history" {
    let history_json = if review_mux_mode.val {
      review_mux_history(ctx.file_path)
    } else {
      load_history(ctx.file_path)
    }
    res_write_head(res, 200, "application/json")
    res_end(res, history_json)
  } else if http_method == "GET" && path == "/review-state" {
    let state_json = if ctx.file_path == "<stdin>" {
      with_review_scope("{\"review\":{\"version\":1,\"branch\":\"stdin\",\"files\":[\"stdin\"],\"rounds\":[],\"comments\":[]},\"diff\":{\"lines\":[]},\"unresolved_count\":0,\"gate_unresolved_count\":0,\"is_loop\":false}", "stdin", "stdin")
    } else {
      review_state_response(ctx.file_path, ctx.is_loop)
    }
    res_write_head(res, 200, "application/json")
    res_end(res, state_json)
  } else if http_method == "GET" && path == "/notify/undelivered" {
    res_set_header(res, "Cache-Control", "no-store")
    res_write_head(res, 200, "application/json")
    res_end(res, undelivered_json(ctx))
  } else if http_method == "GET" && url.has_prefix("/video-timeline?") {
    handle_video_timeline(ctx, url, res)
  } else if share_mode.val && http_method == "POST" {
    res_write_head(res, 405, "application/json")
    res_end(res, "{\"ok\":false,\"error\":\"read_only_share\"}")
  } else if http_method == "POST" &&
    (path == "/notify/retry" || path == "/notify/finish") &&
    !req_same_origin(req) {
    // Resending and ending a held review are page actions; refuse a POST
    // another site (or another localhost port) makes on the human's behalf.
    res_write_head(res, 403, "application/json")
    res_end(res, "{\"ok\":false,\"error\":\"cross_origin\"}")
  } else if http_method == "POST" && path == "/notify/retry" {
    read_body(req, fn(body) {
      let (found, delivered, err) = retry_undelivered(
        ctx,
        json_parse_string("id", body),
      )
      if !found {
        res_write_head(res, 404, "application/json")
        res_end(res, "{\"ok\":false,\"error\":\"not_found\"}")
      } else {
        // Delivering the held verdict completes the review's exit.
        let exiting = delivered && exit_held_delivered()
        res_write_head(res, 200, "application/json")
        if exiting {
          res_on_finish(res, fn() {
            ignore(
              set_timeout(fn() { finish_held_exit("all reviews submitted") }, 30),
            )
          })
        }
        res_end(
          res,
          "{\"ok\":true,\"delivered\":" +
          (if delivered { "true" } else { "false" }) +
          ",\"exiting\":" +
          (if exiting { "true" } else { "false" }) +
          ",\"error\":" +
          json_encode_value(err) +
          "}",
        )
      }
    })
  } else if http_method == "POST" && path == "/notify/finish" {
    // Exit a held review without delivering: the undelivered text still
    // leaves in full through the exit output.
    if exit_held_id.val.length() == 0 {
      res_write_head(res, 409, "application/json")
      res_end(res, "{\"ok\":false,\"error\":\"not_held\"}")
    } else {
      res_write_head(res, 200, "application/json")
      res_on_finish(res, fn() {
        ignore(
          set_timeout(
            fn() { finish_held_exit("exit confirmed with undelivered verdict") },
            30,
          ),
        )
      })
      res_end(res, "{\"ok\":true}")
    }
  } else if http_method == "POST" && path == "/session/open" {
    read_body(req, fn(body) {
      handle_session_open(ctx, body)
      res_write_head(res, 200, "application/json")
      res_end(res, "{\"ok\":true}")
    })
  } else if http_method == "POST" && path == "/close" {
    read_body(req, fn(body) {
      handle_session_close(ctx, body)
      res_write_head(res, 200, "application/json")
      res_end(res, "{\"ok\":true}")
    })
  } else if http_method == "POST" && path == "/comment" {
    read_body(req, fn(body) {
      handle_comment(ctx, body)
      res_write_head(res, 200, "application/json")
      res_end(res, "{\"ok\":true}")
    })
  } else if http_method == "POST" && path == "/review-viewed" {
    read_body(req, fn(body) {
      if ctx.file_path != "<stdin>" {
        update_review_viewed_files(ctx.file_path, body)
      }
      res_write_head(res, 200, "application/json")
      res_end(res, "{\"ok\":true}")
    })
  } else if http_method == "POST" && path == "/go" {
    read_body(req, fn(body) {
      if review_mux_mode.val && ctx.file_path != "<stdin>" {
        let generation = json_parse_int_field("generation", body)
        if !advance_review_mux_round(ctx.file_path, generation) {
          res_write_head(res, 409, "application/json")
          res_end(res, "{\"ok\":false,\"error\":\"round_not_ready\"}")
          return
        }
        all_results.clear()
        refresh_review_mux_html()
        for mux_ctx in active_servers {
          mux_ctx.finished = false
          for client in mux_ctx.sse_clients {
            sse_send(
              client,
              "round",
              review_state_response(mux_ctx.file_path, true),
            )
          }
        }
      } else if ctx.file_path != "<stdin>" {
        handle_go_signal(ctx)
      }
      res_write_head(res, 200, "application/json")
      res_end(res, "{\"ok\":true}")
    })
  } else if http_method == "POST" && path == "/resolve-comment" {
    read_body(req, fn(body) {
      let id = json_parse_string("id", body)
      if !mux_thread_is_owned(ctx, id) {
        res_write_head(res, 400, "application/json")
        res_end(res, "{\"ok\":false,\"error\":\"wrong_file_context\"}")
        return
      }
      let review_json = if ctx.file_path != "<stdin>" {
        read_file_safe(review_json_path_for_file(ctx.file_path))
      } else {
        ""
      }
      let is_round_thread = ctx.file_path != "<stdin>" &&
        review_comment_is_round(review_json, id)
      let should_resolve = ctx.file_path != "<stdin>" &&
        review_comment_is_replyable(review_json, id)
      if should_resolve {
        resolve_review_comment(ctx.file_path, id)
        let audiences = if is_round_thread { active_servers } else { [ctx] }
        for audience in audiences {
          for client in audience.sse_clients {
            sse_send(
              client,
              "resolve",
              review_state_response(audience.file_path, audience.is_loop),
            )
          }
        }
        // After the tabs see the resolve, tell the agent; the response then
        // means the notification has already been attempted.
        notify_thread_resolved(ctx, review_json, id)
      }
      res_write_head(res, 200, "application/json")
      res_end(res, "{\"ok\":true}")
    })
  } else if http_method == "POST" && path == "/reply-comment" {
    read_body(req, fn(body) {
      let id = json_parse_string("id", body)
      let text = json_parse_string("text", body)
      let client_id = json_parse_string("clientId", body)
      let review_scope = json_parse_string("reviewScope", body)
      if ctx.file_path != "<stdin>" && review_scope.length() > 0 && review_scope != review_scope_for(ctx.file_path) {
        res_write_head(res, 409, "application/json")
        res_end(res, "{\"ok\":false,\"error\":\"review_scope_changed\"}")
        return
      }
      let author_raw = json_parse_string("author", body)
      let author = if author_raw.length() > 0 { author_raw } else { "agent" }
      let image = json_parse_string("image", body)
      if !mux_thread_is_owned(ctx, id) {
        res_write_head(res, 400, "application/json")
        res_end(res, "{\"ok\":false,\"error\":\"wrong_file_context\"}")
        return
      }
      if ctx.file_path != "<stdin>" {
        let existing = conversation_existing_id(read_file_safe(review_json_path_for_file(ctx.file_path)), client_id, id, text, author, image, false)
        if existing == "\u0000" {
          res_write_head(res, 409, "application/json")
          res_end(res, "{\"ok\":false,\"error\":\"client_id_conflict\"}")
          return
        }
        if existing.length() > 0 {
          res_write_head(res, 200, "application/json")
          res_end(res, "{\"ok\":true}")
          return
        }
      }
      let is_round_thread = if ctx.file_path != "<stdin>" {
        review_comment_is_round(
          read_file_safe(review_json_path_for_file(ctx.file_path)),
          id,
        )
      } else {
        false
      }
      if ctx.file_path != "<stdin>" {
        let review_path = review_json_path_for_file(ctx.file_path)
        if !review_comment_is_replyable(read_file_safe(review_path), id) {
          res_write_head(res, 409, "application/json")
          res_end(res, "{\"ok\":false,\"error\":\"thread_resolved\"}")
          return
        }
      }
      let attachment_ref = save_conversation_image(ctx, id, image)
      if ctx.file_path != "<stdin>" && image.length() > 0 && attachment_ref.length() == 0 {
        res_write_head(res, 500, "application/json")
        res_end(res, "{\"ok\":false,\"error\":\"image_save_failed\"}")
        return
      }
      if ctx.file_path != "<stdin>" {
        let previous_review = if author == "human" {
          read_file_safe(review_json_path_for_file(ctx.file_path))
        } else {
          ""
        }
        let review_path = review_json_path_for_file(ctx.file_path)
        let save_error = save_conversation_record(review_path, read_file_safe(review_path), id, text, author, attachment_ref, client_id, false)
        if save_error.length() > 0 {
          res_write_head(res, 500, "application/json")
          res_end(res, "{\"ok\":false,\"error\":" + json_encode_value(save_error) + "}")
          return
        }
        if author == "human" {
          let round = current_review_round(ctx.file_path)
          let attachment_path = if attachment_ref.length() > 0 {
            path_resolve(
              path_join(
                review_dir_for_file(ctx.file_path),
                @core.safe_slice(attachment_ref, 2),
              ),
            )
          } else {
            ""
          }
          let attachment_line = if attachment_path.length() > 0 {
            "\nattachment: " + attachment_path
          } else {
            ""
          }
          ignore(notify_reviewer(
            ctx,
            "[yunomi] conversation reply id=" +
            id +
            " round=" +
            round.to_string() +
            reply_notification_context(
              previous_review,
              id,
              review_json_path_for_file(ctx.file_path),
            ) +
            "\nhuman: " +
            @core.expand_notify_escapes(text) +
            attachment_line +
            "\nreply with: yunomi reply " +
            id +
            " <text>\nurl=" +
            review_url(ctx),
          ))
        }
      }
      res_write_head(res, 200, "application/json")
      res_end(res, "{\"ok\":true}")
      if ctx.file_path != "<stdin>" {
        let round = current_review_round(ctx.file_path)
        let reply_event = "{\"id\":" +
          json_encode_value(id) +
          ",\"text\":" +
          json_encode_value(text) +
          ",\"author\":" +
          json_encode_value(author) +
          ",\"clientId\":" + json_encode_value(client_id) +
          ",\"round\":" +
          round.to_string() +
          "}"
        let audiences = if is_round_thread { active_servers } else { [ctx] }
        for audience in audiences {
          for client in audience.sse_clients {
            sse_send(client, "reply", reply_event)
            sse_send(
              client,
              "round",
              review_state_response(audience.file_path, audience.is_loop),
            )
          }
        }
      }
    })
  } else if http_method == "POST" && path == "/create-global-comment" {
    read_body(req, fn(body) {
      let text = json_parse_string("text", body)
      let client_id = json_parse_string("clientId", body)
      let review_scope = json_parse_string("reviewScope", body)
      if ctx.file_path != "<stdin>" && review_scope.length() > 0 && review_scope != review_scope_for(ctx.file_path) {
        res_write_head(res, 409, "application/json")
        res_end(res, "{\"ok\":false,\"error\":\"review_scope_changed\"}")
        return
      }
      let image = json_parse_string("image", body)
      if text.trim().length() == 0 && image.length() == 0 {
        res_write_head(res, 400, "application/json")
        res_end(res, "{\"ok\":false,\"error\":\"empty_comment\"}")
        return
      }
      if ctx.file_path == "<stdin>" {
        res_write_head(res, 409, "application/json")
        res_end(res, "{\"ok\":false,\"error\":\"review_not_persistent\"}")
        return
      }
      ensure_review_state(ctx.file_path)
      let review_path = review_json_path_for_file(ctx.file_path)
      let review_json = read_file_safe(review_path)
      let existing = conversation_existing_id(review_json, client_id, "", text, "human", image, true)
      if existing == "\u0000" {
        res_write_head(res, 409, "application/json")
        res_end(res, "{\"ok\":false,\"error\":\"client_id_conflict\"}")
        return
      }
      if existing.length() > 0 {
        res_write_head(res, 200, "application/json")
        res_end(res, "{\"ok\":true,\"id\":" + json_encode_value(existing) + "}")
        return
      }
      if !review_can_create_global_comment(review_json) {
        res_write_head(res, 409, "application/json")
        res_end(res, "{\"ok\":false,\"error\":\"conversation_open\"}")
        return
      }
      let id = next_global_comment_id(review_json)
      let attachment_ref = save_conversation_image(ctx, id, image)
      if image.length() > 0 && attachment_ref.length() == 0 {
        res_write_head(res, 500, "application/json")
        res_end(res, "{\"ok\":false,\"error\":\"image_save_failed\"}")
        return
      }
      let save_error = save_conversation_record(review_path, review_json, id, text, "human", attachment_ref, client_id, true)
      if save_error.length() > 0 {
        res_write_head(res, 500, "application/json")
        res_end(res, "{\"ok\":false,\"error\":" + json_encode_value(save_error) + "}")
        return
      }
      let round = current_review_round(ctx.file_path)
      let attachment_path = if attachment_ref.length() > 0 {
        path_resolve(
          path_join(
            review_dir_for_file(ctx.file_path),
            @core.safe_slice(attachment_ref, 2),
          ),
        )
      } else {
        ""
      }
      let attachment_line = if attachment_path.length() > 0 {
        "\nattachment: " + attachment_path
      } else {
        ""
      }
      ignore(notify_reviewer(
        ctx,
        "[yunomi] global comment id=" +
        id +
        " round=" +
        round.to_string() +
        "\nhuman: " +
        @core.expand_notify_escapes(text) +
        attachment_line +
        "\nreply with: yunomi reply " +
        id +
        " <text>\nurl=" +
        review_url(ctx),
      ))
      res_write_head(res, 200, "application/json")
      res_end(res, "{\"ok\":true,\"id\":" + json_encode_value(id) + "}")
      for mux_ctx in active_servers {
        for client in mux_ctx.sse_clients {
          sse_send(
            client,
            "round",
            review_state_response(mux_ctx.file_path, mux_ctx.is_loop),
          )
        }
      }
    })
  } else if http_method == "POST" && path == "/decision" {
    read_body(req, fn(body) {
      handle_decision(ctx, body)
      res_write_head(res, 200, "application/json")
      res_end(res, "{\"ok\":true}")
    })
  } else if http_method == "POST" && path == "/exit" {
    read_body(req, fn(body) {
      // Already submitted and waiting on the verdict's delivery: a repeated
      // submit must not record or notify the verdict a second time.
      if exit_held_id.val.length() > 0 {
        res_write_head(res, 200, "application/json")
        res_end(res, "{\"ok\":true,\"held\":true}")
        return
      }
      // The same verdict submitted again in a round that already requested
      // changes (a repeated click before the tab leaves) is not recorded or
      // sent twice. A different submit in that round is a replacement and
      // goes through as before.
      let round_submit_key = if ctx.file_path != "<stdin>" &&
        ctx.is_loop &&
        !review_mux_mode.val {
        ctx.file_path +
        "\n" +
        current_review_round(ctx.file_path).to_string() +
        "\n" +
        body
      } else {
        ""
      }
      if round_submit_key.length() > 0 &&
        round_submit_key == last_round_submit.val &&
        review_round_awaiting_go(
          read_file_safe(review_json_path_for_file(ctx.file_path)),
        ) {
        log_session_event(
          "ignored repeated submit for already submitted round file=\{ctx.filename}",
        )
        res_write_head(res, 200, "application/json")
        res_end(res, "{\"ok\":true,\"already_submitted\":true}")
        return
      }
      if ctx.file_path != "<stdin>" &&
        ctx.is_loop &&
        json_parse_string("decision", body) == "approve" &&
        review_prior_unresolved_count(ctx.file_path) > 0 {
        res_write_head(res, 409, "application/json")
        res_end(res, "{\"ok\":false,\"error\":\"unresolved_comments\"}")
        return
      }
      let should_exit = handle_submit(ctx, body)
      if round_submit_key.length() > 0 {
        last_round_submit.val = round_submit_key
      }
      if last_mux_submit_status.val == "stale" {
        res_write_head(res, 409, "application/json")
        res_end(res, "{\"ok\":false,\"error\":\"stale_generation\"}")
        return
      }
      if exit_held_id.val.length() > 0 {
        res_write_head(res, 200, "application/json")
        res_end(res, "{\"ok\":true,\"held\":true}")
        return
      }
      res_write_head(res, 200, "application/json")
      // Wait for the response to actually finish sending before killing
      // the process — process.exit() is synchronous/immediate, so calling
      // it before this event would truncate the very response that tells
      // the browser the submit succeeded, leaving its client-side
      // success callback (which hides the Submit Review dialog and closes
      // the tab) never invoked.
      if should_exit {
        // res "finish" fires once Node's http layer considers the response
        // fully written, but that's the JS-visible signal only — the
        // underlying OS socket write can still be in flight a moment
        // longer. A short extra delay after "finish" (instead of exiting
        // synchronously inside the handler) gives the loopback socket time
        // to actually deliver the bytes before the process dies.
        res_on_finish(res, fn() {
          ignore(
            set_timeout(fn() { exit_process("all reviews submitted", 0) }, 30),
          )
        })
      }
      res_end(res, "{\"ok\":true}")
    })
  } else if http_method == "HEAD" {
    // HEAD: same as GET but no body
    if is_index_url(url) {
      res_write_head(res, 200, "text/html; charset=utf-8")
      res_end(res, "")
    } else if path == "/healthz" {
      res_write_head(res, 200, "application/json")
      res_end(res, "")
    } else if path == "/ui.js" {
      res_write_head(res, 200, "application/javascript; charset=utf-8")
      res_end(res, "")
    } else if path == "/history" {
      res_write_head(res, 200, "application/json")
      res_end(res, "")
    } else {
      serve_static_file_head(ctx, static_url, res)
    }
  } else if http_method == "GET" {
    // Static file serving (images, videos, etc.) relative to file's directory
    serve_static_file(ctx, static_url, req, res)
  } else {
    res_write_head(res, 404, "text/plain")
    res_end(res, "Not Found")
  }
}

///|
/// MIME type lookup by extension
fn get_mime_type(ext : String) -> String {
  match ext {
    ".png" => "image/png"
    ".jpg" | ".jpeg" => "image/jpeg"
    ".gif" => "image/gif"
    ".webp" => "image/webp"
    ".svg" => "image/svg+xml"
    ".ico" => "image/x-icon"
    ".mp4" => "video/mp4"
    ".webm" => "video/webm"
    ".mov" => "video/quicktime"
    ".avi" => "video/x-msvideo"
    ".mkv" => "video/x-matroska"
    ".m4v" => "video/x-m4v"
    ".ogv" => "video/ogg"
    ".css" => "text/css"
    ".js" => "application/javascript"
    ".json" => "application/json"
    ".pdf" => "application/pdf"
    ".woff" => "font/woff"
    ".woff2" => "font/woff2"
    _ => "application/octet-stream"
  }
}

///|
/// Serve static files relative to the reviewed file's directory
fn serve_static_file(
  ctx : ServerContext,
  url : String,
  req : JsValue,
  res : JsValue,
) -> Unit {
  // Decode URL path (strip query string)
  let url_path = {
    let qmark = index_of(url, '?')
    if qmark >= 0 {
      @core.safe_slice_range(url, 0, qmark)
    } else {
      url
    }
  }
  // Remove leading slash
  let relative_path = if url_path.has_prefix("/") {
    @core.safe_slice(url_path, 1)
  } else {
    url_path
  }
  // Security: prevent path traversal
  if relative_path.contains("..") {
    res_write_head(res, 403, "text/plain")
    res_end(res, "Forbidden")
    return
  }
  // Review attachments live with review.json; document media stays relative
  // to the reviewed file.
  let base_dir = if relative_path.has_prefix("comment-attachments/") {
    review_dir_for_file(ctx.file_path)
  } else {
    path_dirname(ctx.file_path)
  }
  let static_path = path_join(base_dir, relative_path)
  // Ensure resolved path is under base_dir
  let resolved_static = path_resolve(static_path)
  let resolved_base = path_resolve(base_dir)
  if !@core.is_path_under(resolved_base, resolved_static) {
    res_write_head(res, 403, "text/plain")
    res_end(res, "Forbidden")
    return
  }
  if exists_sync(resolved_static) && is_file_sync(resolved_static) {
    let ext = path_extname(resolved_static).to_lower()
    let content_type = get_mime_type(ext)
    // Video files: support Range requests for seeking
    let is_video = content_type.has_prefix("video/")
    let range = req_range_header(req)
    if is_video && range.length() > 0 {
      pipe_file_range(resolved_static, res, content_type, range)
    } else {
      pipe_file_to_response(resolved_static, res, content_type)
    }
  } else {
    res_write_head(res, 404, "text/plain")
    res_end(res, "Not Found")
  }
}

///|
/// Serve static file HEAD request (headers only, no body)
fn serve_static_file_head(
  ctx : ServerContext,
  url : String,
  res : JsValue,
) -> Unit {
  let url_path = {
    let qmark = index_of(url, '?')
    if qmark >= 0 {
      @core.safe_slice_range(url, 0, qmark)
    } else {
      url
    }
  }
  let relative_path = if url_path.has_prefix("/") {
    @core.safe_slice(url_path, 1)
  } else {
    url_path
  }
  if relative_path.contains("..") {
    res_write_head(res, 403, "text/plain")
    res_end(res, "")
    return
  }
  let base_dir = if relative_path.has_prefix("comment-attachments/") {
    review_dir_for_file(ctx.file_path)
  } else {
    path_dirname(ctx.file_path)
  }
  let static_path = path_join(base_dir, relative_path)
  let resolved_static = path_resolve(static_path)
  let resolved_base = path_resolve(base_dir)
  if !@core.is_path_under(resolved_base, resolved_static) {
    res_write_head(res, 403, "text/plain")
    res_end(res, "")
    return
  }
  if exists_sync(resolved_static) && is_file_sync(resolved_static) {
    let ext = path_extname(resolved_static).to_lower()
    let content_type = get_mime_type(ext)
    let stat = fs_stat_sync(resolved_static)
    let size = js_stat_size(stat)
    res_set_header(res, "Accept-Ranges", "bytes")
    res_write_head_with_headers(res, 200, content_type, size, true)
    res_end(res, "")
  } else {
    res_write_head(res, 404, "text/plain")
    res_end(res, "")
  }
}

///|
/// Remove SSE client by reference equality
extern "js" fn js_ref_eq(a : JsValue, b : JsValue) -> Bool =
  #|(a, b) => a === b

///|
fn remove_sse_client(ctx : ServerContext, client : JsValue) -> Unit {
  let mut idx = -1
  for i, c in ctx.sse_clients {
    if js_ref_eq(c, client) {
      idx = i
      break
    }
  }
  if idx >= 0 && idx < ctx.sse_clients.length() {
    ignore(ctx.sse_clients.remove(idx))
  }
}

///|
fn has_active_tab(ctx : ServerContext, tab_id : String) -> Bool {
  for existing in ctx.active_tabs {
    if existing == tab_id {
      return true
    }
  }
  false
}

///|
fn add_active_tab(ctx : ServerContext, tab_id : String) -> Unit {
  if tab_id.length() == 0 || has_active_tab(ctx, tab_id) {
    return
  }
  ctx.active_tabs.push(tab_id)
}

///|
fn remove_active_tab(ctx : ServerContext, tab_id : String) -> Unit {
  if tab_id.length() == 0 {
    return
  }
  let mut idx = -1
  for i, existing in ctx.active_tabs {
    if existing == tab_id {
      idx = i
      break
    }
  }
  if idx >= 0 && idx < ctx.active_tabs.length() {
    ignore(ctx.active_tabs.remove(idx))
  }
}

///|
fn write_review_decision(
  file_path : String,
  line : Int,
  text : String,
  checked : Bool,
  now : String,
) -> String {
  ensure_review_state(file_path)
  let path = review_json_path_for_file(file_path)
  let display_file = review_display_file(file_path)
  let existing = read_file_safe(path)
  let updated = js_upsert_decision_review_json(
    existing,
    current_branch(),
    display_file,
    crypto_sha256(display_file),
    line,
    text,
    checked,
    now,
  )
  write_file_sync(path, updated)
  path
}

///|
fn notification_quote(text : String) -> String {
  let trimmed = text.trim().to_owned()
  if trimmed.to_array().length() > 200 {
    @core.safe_slice_range(trimmed, 0, 200) + "…"
  } else {
    trimmed
  }
}

///|
fn format_notification_quote(text : String) -> String {
  let quote = notification_quote(text)
  if quote.length() == 0 {
    return ""
  }
  let buf = StringBuilder::new()
  for line in quote.split("\n") {
    buf.write_string("\n> ")
    buf.write_string(line.to_owned())
  }
  buf.to_string()
}

///|
fn comment_quote_for_row(ctx : ServerContext, line : Int) -> String {
  let source = if ctx.file_path == "<stdin>" {
    ctx.source_text
  } else {
    decode_file(ctx.file_path, encoding_override.val)
  }
  notification_quote(
    @core.quote_source_line(@core.split_to_lines(source), line - 1),
  )
}

///|
fn update_task_decision_source(
  ctx : ServerContext,
  line : Int,
  checked : Bool,
) -> Bool {
  if ctx.file_path == "<stdin>" {
    return false
  }
  let content = decode_file(ctx.file_path, encoding_override.val)
  let updated = js_replace_task_checkbox_line(content, line, checked)
  if updated.length() == 0 {
    return false
  }
  ctx.decision_source_change_pending = true
  write_file_sync(ctx.file_path, updated)
  ctx.html_cache = load_and_build_html(ctx)
  true
}

///|
fn decision_url(ctx : ServerContext) -> String {
  "http://127.0.0.1:\{ctx.port}"
}

///|
fn notify_decision(
  ctx : ServerContext,
  line : Int,
  quote : String,
  checked : Bool,
) -> Unit {
  let quote_line = if quote.length() > 0 { "\n> " + quote } else { "" }
  let msg = "[yunomi] decision \{ctx.filename}:\{line} checked=\{checked.to_string()}" +
    quote_line +
    "\nurl=" +
    decision_url(ctx)
  ignore(deliver_notify(ctx, msg, "yunomi decision: notify failed: "))
}

///|
fn handle_decision(ctx : ServerContext, body : String) -> Unit {
  if ctx.finished {
    return
  }
  let line = @core.parse_int_safe(json_parse_string("line", body))
  if line <= 0 {
    console_error("yunomi decision: invalid line")
    return
  }
  let text = json_parse_string("text", body)
  let checked = json_parse_string("checked", body) == "true"
  let timestamp = iso_now()
  ignore(update_task_decision_source(ctx, line, checked))
  let source_quote = comment_quote_for_row(ctx, line)
  let quote = if source_quote.length() > 0 {
    source_quote
  } else {
    notification_quote(text)
  }
  ignore(write_review_decision(ctx.file_path, line, text, checked, timestamp))
  let event = "{\"type\":\"decision\",\"file\":" +
    json_encode_value(ctx.filename) +
    ",\"line\":\{line},\"text\":" +
    json_encode_value(text) +
    ",\"quote\":" +
    json_encode_value(quote) +
    ",\"checked\":" +
    checked.to_string() +
    ",\"decided_at\":" +
    json_encode_value(timestamp) +
    "}"
  append_live_log(event)
  for client in ctx.sse_clients {
    sse_send(client, "decision", event)
  }
  notify_decision(ctx, line, quote, checked)
}

///|
/// Handle real-time comment from browser
fn handle_comment(ctx : ServerContext, body : String) -> Unit {
  if ctx.finished {
    return
  }
  let event_type = json_parse_string("type", body)
  // The questions stepper posts here too (app.mbt's
  // send_answer_event_to_server) instead of a dedicated endpoint — it's the
  // same real-time IPC channel comments already use, just a different
  // JSONL shape so an agent tailing the live log can tell "answer" events
  // apart from "comment" events without guessing from field presence.
  if event_type == "answer" {
    handle_answer_event(ctx, body)
    return
  }
  // Build JSONL entry: {timestamp, file, type, ...comment_data}
  let timestamp = iso_now()
  let buf = StringBuilder::new()
  buf.write_string("{\"timestamp\":\"")
  buf.write_string(@core.escape_js_string(timestamp))
  buf.write_string("\",\"file\":\"")
  buf.write_string(@core.escape_js_string(ctx.filename))
  buf.write_string("\",\"type\":\"")
  buf.write_string(
    @core.escape_js_string(
      if event_type.length() > 0 {
        event_type
      } else {
        "comment"
      },
    ),
  )
  buf.write_string("\"")
  let key = json_parse_string("key", body)
  if key.length() > 0 {
    buf.write_string(",\"key\":")
    buf.write_string(json_encode_value(key))
  }
  let row = json_parse_string("row", body)
  buf.write_string(",\"row\":")
  buf.write_string(if row.length() > 0 { row } else { "0" })
  let line = json_parse_int_field("row", body) + 1
  let col = json_parse_string("col", body)
  buf.write_string(",\"col\":")
  buf.write_string(if col.length() > 0 { col } else { "0" })
  let text = json_parse_string("text", body)
  if text.length() > 0 {
    buf.write_string(",\"text\":")
    buf.write_string(json_encode_value(text))
  }
  let author = json_parse_string("author", body)
  if author.length() > 0 {
    buf.write_string(",\"author\":")
    buf.write_string(json_encode_value(author))
  }
  let has_image = json_parse_string("hasImage", body)
  let image = json_parse_string("image", body)
  let attachment = if event_type == "send-now" && ctx.file_path != "<stdin>" && image.length() > 0 {
    save_comment_image(ctx, safe_attachment_name_component(key) + "-root-" + gen_instance_id() + "." + extract_base64_ext(image), image)
  } else { "" }
  let target = json_parse_string("target", body)
  let source = if ctx.file_path == "<stdin>" { ctx.source_text } else { decode_file(ctx.file_path, encoding_override.val) }
  let source_lines = @core.split_to_lines(source)
  let source_quote = if line > 0 && line <= source_lines.length() { source_lines[line - 1].trim().to_owned() } else { "" }
  let selected_quote = json_parse_string("quote", body)
  let quote = notification_quote(if selected_quote.length() > 0 {
    selected_quote
  } else {
    @core.comment_display_quote(
      if source_quote.length() > 0 { source_quote } else { target },
      json_parse_string("value", body),
      json_parse_string("element_text", body),
    )
  })
  buf.write_string(",\"quote\":")
  buf.write_string(json_encode_value(quote))
  if target.length() > 0 {
    buf.write_string(",\"target\":")
    buf.write_string(json_encode_value(target))
  }
  if has_image == "true" {
    buf.write_string(",\"hasImage\":true")
  }
  buf.write_string("}")
  append_live_log(buf.to_string())
  if (text.length() > 0 || attachment.length() > 0) && event_type == "send-now" && ctx.file_path != "<stdin>" {
    let id = if key.length() > 0 { key } else { "draft" }
    update_review_on_send_now(
      ctx.file_path,
      id,
      line,
      json_parse_int_field("col", body),
      text,
      target,
      selected_quote=json_parse_string("quote", body),
      value=json_parse_string("value", body),
      attachment~,
    )
  }
  if text.length() > 0 && event_type == "comment" && ctx.file_path != "<stdin>" {
    let line = json_parse_int_field("row", body)
    let writer = if author.length() > 0 { author } else { "agent" }
    update_review_on_cli_comment(ctx.file_path, key, line, text, writer)
  }
  if (text.length() > 0 || attachment.length() > 0) && event_type != "delete" {
    let round = if ctx.file_path == "<stdin>" {
      1
    } else {
      current_review_round(ctx.file_path)
    }
    let id = if key.length() > 0 { key } else { "draft" }
    let label = if event_type == "send-now" { "send-now" } else { "comment" }
    let target_suffix = if target.length() > 0 {
      " target=" + target
    } else {
      ""
    }
    let quote_line = format_notification_quote(quote)
    ignore(notify_reviewer(
      ctx,
      "[yunomi] " +
      label +
      " " +
      ctx.filename +
      ":" +
      line.to_string() +
      (if col.length() > 0 && col != "0" && (json_parse_string("value", body).has_prefix("Markdown table cell") || json_parse_string("element_text", body).has_prefix("Markdown table cell")) { " col=" + col } else { "" }) +
      " id=" +
      id +
      " round=" +
      round.to_string() +
      target_suffix +
      quote_line +
      "\nhuman: " +
      @core.expand_notify_escapes(text) +
      (if attachment.length() > 0 { "\nattachment: " + path_join(review_dir_for_file(ctx.file_path), attachment) } else { "" }) +
      "\nurl=" +
      review_url(ctx),
    ))
  }
  // Notify SSE clients about the comment event
  for client in ctx.sse_clients {
    sse_send(
      client,
      if event_type == "send-now" {
        "send-now"
      } else {
        "comment"
      },
      buf.to_string(),
    )
  }
}

///|
/// Handle a single frontmatter-question answer, fired the instant the
/// human clicks "Next"/"Complete" on the questions stepper — well before
/// the eventual /exit submit. Appended to the same live log file as
/// comments (see init_live_log) so an AI agent tailing that JSONL sees each
/// answer in real time instead of only finding out at the very end of the
/// review, which was the whole point of the redesign: "回答書いた後すぐに
/// あなたに伝わってほしい".
fn handle_answer_event(ctx : ServerContext, body : String) -> Unit {
  let id = json_parse_string("id", body)
  let question = json_parse_string("question", body)
  let answer = json_parse_string("answer", body)
  let buf = StringBuilder::new()
  buf.write_string("{\"type\":\"answer\",\"id\":")
  buf.write_string(json_encode_value(id))
  buf.write_string(",\"question\":")
  buf.write_string(json_encode_value(question))
  buf.write_string(",\"answer\":")
  buf.write_string(json_encode_value(answer))
  buf.write_string(",\"file\":")
  buf.write_string(json_encode_value(ctx.filename))
  buf.write_string(",\"ts\":")
  buf.write_string(json_encode_value(iso_now()))
  buf.write_string("}")
  append_live_log(buf.to_string())
  for client in ctx.sse_clients {
    sse_send(client, "answer", buf.to_string())
  }
}

///|
/// Returns true when this submission completed the review (all expected
/// files reported in) and the process should exit — the caller decides
/// when to call exit_process(). The explicit /exit HTTP route waits until
/// its response has finished sending (see handle_request).
fn handle_submit(ctx : ServerContext, body : String) -> Bool {
  if ctx.finished {
    log_session_event(
      "ignored submit for finished context file=\{ctx.filename}",
    )
    return false
  }
  if review_mux_mode.val && ctx.file_path != "<stdin>" {
    let preflight = review_mux_preflight(ctx.file_path, body)
    if preflight == "stale" || preflight == "retry" {
      last_mux_submit_status.val = preflight
      return false
    }
  }
  let summary = json_parse_string("summary", body)
  // Parse comments from JSON body
  let raw_comments = json_parse_comments(body)
  let comments : Array[@core.Comment] = []
  let output_dir = path_join(os_homedir(), ".yunomi/outputs")
  let review_file = if ctx.file_path == "<stdin>" {
    "<stdin>"
  } else {
    review_display_file(ctx.file_path)
  }
  let attachment_dir = if ctx.file_path == "<stdin>" {
    ""
  } else {
    path_join(review_dir_for_file(ctx.file_path), "comment-attachments")
  }
  // Save summary images
  let images = json_parse_images(body)
  let summary_image_paths : Array[String] = []
  let summary_attachment_refs : Array[String] = []
  if server_instance_id.val.length() == 0 {
    server_instance_id.val = gen_instance_id()
  }
  let summary_submit_id = gen_instance_id()
  for i, img in images {
    if img.length() > 0 {
      let ext = extract_base64_ext(img)
      let filename = summary_image_filename(
        server_instance_id.val,
        summary_submit_id,
        i,
        ext,
      )
      if filename.length() > 0 {
        let path = base64_to_named_file(img, output_dir, filename)
        if path.length() > 0 {
          summary_image_paths.push(path)
          if ctx.file_path != "<stdin>" {
            let ref = save_comment_image(ctx, filename, img)
            if ref.length() > 0 { summary_attachment_refs.push(ref) }
          }
        }
      }
    }
  }
  let comment_image_paths : Array[String] = []
  let comment_attachment_refs : Array[String] = []
  let mut comment_img_idx = images.length()
  let current_round = if ctx.file_path != "<stdin>" {
    current_review_round(ctx.file_path)
  } else {
    1
  }
  let mut comment_seq = if ctx.file_path != "<stdin>" {
    next_review_comment_seq(ctx.file_path, current_round)
  } else {
    1
  }
  for c in raw_comments {
    if c.length() >= 5 && c[4].length() > 0 {
      comment_image_paths.push(
        base64_to_file(c[4], output_dir, comment_img_idx),
      )
      let attachment_ext = extract_base64_ext(c[4])
      let attachment_name = if attachment_ext.length() > 0 {
        "c-\{current_round}-\{comment_seq}.\{attachment_ext}"
      } else {
        ""
      }
      if attachment_dir.length() > 0 && attachment_name.length() > 0 {
        ignore(base64_to_named_file(c[4], attachment_dir, attachment_name))
        comment_attachment_refs.push("./comment-attachments/" + attachment_name)
      } else {
        comment_attachment_refs.push("")
      }
      comment_img_idx = comment_img_idx + 1
    } else {
      comment_image_paths.push("")
      comment_attachment_refs.push("")
    }
    if c.length() >= 3 {
      comment_seq = comment_seq + 1
    }
  }
  // Source lines for quoting: agents consuming the verdict YAML only get a
  // row number otherwise, and resolving it against the file themselves is
  // error-prone (the documented schema promises `value: the line content`).
  let source_lines : Array[String] = if raw_comments.length() > 0 {
    if ctx.file_path == "<stdin>" {
      @core.split_to_lines(ctx.source_text)
    } else {
      @core.split_to_lines(decode_file(ctx.file_path, encoding_override.val))
    }
  } else {
    []
  }
  for i, c in raw_comments {
    if c.length() >= 3 {
      let row = @core.parse_int_safe(c[0])
      let col = @core.parse_int_safe(c[1])
      let sent_value = if c.length() > 3 { c[3] } else { "" }
      let image_path = if i < comment_image_paths.length() {
        comment_image_paths[i]
      } else {
        ""
      }
      let end_row = if c.length() > 5 {
        @core.parse_int_safe(c[5])
      } else {
        row
      }
      let end_col = if c.length() > 6 {
        @core.parse_int_safe(c[6])
      } else {
        col
      }
      let selector = if c.length() > 7 { c[7] } else { "" }
      let bounds = if c.length() > 8 { c[8] } else { "" }
      let element_text = if c.length() > 9 { c[9] } else { "" }
      // The quote must name the exact line the human pointed at. Falling back
      // to comment_snippet here would quote three lines above the target,
      // since that helper returns a row-3..row+3 window.
      let quote = if c.length() > 10 && c[10].length() > 0 {
        c[10]
      } else {
        js_quote_from_candidates(
          sent_value,
          element_text,
          @core.quote_source_line(source_lines, row),
        )
      }
      let attachment_ref = if i < comment_attachment_refs.length() {
        comment_attachment_refs[i]
      } else {
        ""
      }
      let attachments : Array[String] = []
      if attachment_ref.length() > 0 {
        attachments.push(attachment_ref)
      }
      comments.push({
        file: Some(review_file),
        row,
        col,
        end_row: Some(end_row),
        end_col: Some(end_col),
        text: c[2],
        quote: Some(quote),
        value: if sent_value.length() > 0 {
          sent_value
        } else {
          @core.quote_source_line(source_lines, row)
        },
        snippet: Some(comment_snippet(source_lines, row)),
        context_before: comment_context_before(source_lines, row),
        context_after: comment_context_after(source_lines, row),
        selector: Some(selector),
        bounds: Some(bounds),
        element_text: Some(element_text),
        attachments: Some(attachments),
        image_path,
      })
    }
  }
  let answers = json_parse_json_field("yunomiAnswers", body)
  let raw_merr = json_parse_mermaid_errors(body)
  let mermaid_errors : Array[@core.MermaidError] = []
  for me in raw_merr {
    if me.length() >= 2 {
      mermaid_errors.push({ line: @core.parse_int_safe(me[0]), message: me[1] })
    }
  }
  let decision_str = json_parse_string("decision", body)
  let decision = @core.ReviewDecision::from_string(decision_str)
  let action_str = json_parse_string("action", body)
  let action = @core.ReviewAction::from_string(action_str)
  log_session_event(
    "submit file=\{ctx.filename} comments=\{raw_comments.length()} summary_len=\{summary.length()} decision=\{decision_str} action=\{action_str}",
  )
  let result : @core.ReviewResult = {
    file: review_file,
    mode: ctx.mode,
    comments,
    summary,
    summary_images: summary_image_paths,
    answers,
    mermaid_errors,
    decision,
    action,
  }
  let persisted_body = if ctx.file_path == "<stdin>" {
    body
  } else {
    json_with_comment_image_paths(
      body,
      FixedArray::from_array(comment_image_paths),
      FixedArray::from_array(comment_attachment_refs),
      summary_refs=FixedArray::from_array(summary_attachment_refs),
    )
  }
  if review_mux_mode.val && ctx.file_path != "<stdin>" {
    let status = review_mux_submit(
      ctx.file_path,
      body,
      persisted_body,
      mux_review_files(),
      source_lines,
    )
    last_mux_submit_status.val = status
    if status == "stale" || status == "retry" {
      return false
    }
    replace_mux_result(result)
    console_log(
      "Received review for \{ctx.filename} (\{comments.length()} comments)",
    )
    let verdict_undelivered = notify_reviewer(
      ctx,
      verdict_notify_message(
        ctx,
        decision_str,
        action_str,
        comments.length(),
        summary,
      ),
    )
    if status == "complete_changes" {
      process_stdout_write(@core.reviews_to_yaml(ordered_mux_results()))
      console_log(
        "[yunomi] request_changes received; full summary/comments: " +
        review_json_hint(ctx) +
        " (if launched via `herdr run`, read `herdr job log <job>` first; via `ikesu run`, read `ikesu log <job>` first); next: fix the review items, then run `npx yunomi go`",
      )
      return false
    }
    if status == "complete_approve" {
      ctx.finished = true
      process_stdout_write(@core.reviews_to_yaml(ordered_mux_results()))
      console_log(
        "[yunomi] review complete; full summary/comments: " +
        review_json_hint(ctx) +
        " (if launched via `herdr run`, read `herdr job log <job>` first; via `ikesu run`, read `ikesu log <job>` first)",
      )
      for srv in active_servers {
        if srv.file_path != "<stdin>" {
          unwatch_file(srv.file_path)
        }
      }
      if verdict_undelivered.length() > 0 {
        hold_exit(ctx, verdict_undelivered)
        return false
      }
      cleanup_server_locks()
      return true
    }
    return false
  }
  last_mux_submit_status.val = ""
  all_results.push(result)
  if ctx.file_path != "<stdin>" {
    update_review_on_submit(
      ctx.file_path,
      persisted_body,
      source_lines,
      current_round,
    )
  }
  // Save to history (including decision-only submits)
  if comments.length() > 0 || summary.length() > 0 || decision is Some(_) {
    let entry_buf = StringBuilder::new()
    entry_buf.write_string("{\"timestamp\":\"")
    entry_buf.write_string(iso_now())
    entry_buf.write_string("\",\"file\":\"")
    entry_buf.write_string(@core.escape_js_string(ctx.filename))
    entry_buf.write_string("\",\"summary\":\"")
    entry_buf.write_string(@core.escape_js_string(summary))
    entry_buf.write_string("\",\"commentCount\":")
    entry_buf.write_string(comments.length().to_string())
    entry_buf.write_string(",\"decision\":\"")
    entry_buf.write_string(@core.escape_js_string(decision_str))
    entry_buf.write_string("\",\"roundCount\":")
    entry_buf.write_string(current_round.to_string())
    entry_buf.write_string(",\"summaryAttachments\":[")
    for i, ref in summary_attachment_refs {
      if i > 0 { entry_buf.write_char(',') }
      entry_buf.write_string(json_encode_value(ref))
    }
    entry_buf.write_string("]}")
    save_history(ctx.file_path, entry_buf.to_string())
  }
  console_log(
    "Received review for \{ctx.filename} (\{comments.length()} comments)",
  )
  let verdict_undelivered = notify_reviewer(
    ctx,
    verdict_notify_message(
      ctx,
      decision_str,
      action_str,
      comments.length(),
      summary,
    ),
  )
  let loop_waiting = ctx.is_loop && decision_str == "request_changes"
  if loop_waiting {
    let yaml = @core.reviews_to_yaml(all_results)
    process_stdout_write(yaml)
    all_results.clear()
    console_log(
      "[yunomi] request_changes received; full summary/comments: " +
      review_json_hint(ctx) +
      " (if launched via `herdr run`, read `herdr job log <job>` first; via `ikesu run`, read `ikesu log <job>` first); next: fix the review items, then run `npx yunomi go`",
    )
    false
  } else if all_results.length() >= expected_count.val {
    ctx.finished = true
    let yaml = @core.reviews_to_yaml(all_results)
    process_stdout_write(yaml)
    console_log(
      "[yunomi] review complete; full summary/comments: " +
      review_json_hint(ctx) +
      " (if launched via `herdr run`, read `herdr job log <job>` first; via `ikesu run`, read `ikesu log <job>` first)",
    )
    for srv in active_servers {
      if srv.file_path != "<stdin>" {
        unwatch_file(srv.file_path)
      }
    }
    if verdict_undelivered.length() > 0 {
      hold_exit(ctx, verdict_undelivered)
      return false
    }
    cleanup_server_locks()
    true
  } else {
    false
  }
}

///|
fn handle_session_open(ctx : ServerContext, body : String) -> Unit {
  // A held review is finished but still served; its tabs keep registering
  // so a reload is not mistaken for the last tab closing.
  if ctx.finished && exit_held_id.val.length() == 0 {
    log_session_event("ignored open for finished context file=\{ctx.filename}")
    return
  }
  let tab_id = json_parse_string("tabId", body)
  let instance_id = json_parse_string("instanceId", body)
  if tab_id.length() == 0 || instance_id.length() == 0 {
    log_session_event("ignored open missing id file=\{ctx.filename}")
    return
  }
  add_active_tab(ctx, tab_id)
  ctx.active_tab_instances.set(tab_id, instance_id)
  if ctx.pending_close_notify.contains(tab_id) {
    ignore(ctx.pending_close_notify.remove(tab_id))
    log_session_event(
      "reopen within grace cancels close notify file=\{ctx.filename} tab=\{tab_id}",
    )
  }
  log_session_event(
    "open file=\{ctx.filename} tab=\{tab_id} instance=\{instance_id} active=\{ctx.active_tabs.length()}",
  )
}

///|
/// Defer the "tab closed" notification by `close_notify_grace_ms`. If the same
/// tab re-registers (reload / navigation) before the window elapses, the
/// pending entry is dropped by handle_session_open and nothing is sent.
fn schedule_close_notify(ctx : ServerContext, tab_id : String) -> Unit {
  ctx.pending_close_notify.clear()
  ctx.close_notify_seq = ctx.close_notify_seq + 1
  let seq = ctx.close_notify_seq
  ctx.pending_close_notify.set(tab_id, seq)
  ignore(
    set_timeout(
      fn() {
        match ctx.pending_close_notify.get(tab_id) {
          Some(pending) if pending == seq => {
            ignore(ctx.pending_close_notify.remove(tab_id))
            if ctx.finished || ctx.active_tabs.length() > 0 {
              log_session_event(
                "close notify skipped file=\{ctx.filename} tab=\{tab_id} finished=\{ctx.finished}",
              )
              return
            }
            ctx.pending_close_notify.clear()
            log_session_event(
              "close notify file=\{ctx.filename} tab=\{tab_id} active=\{ctx.active_tabs.length()}",
            )
            ignore(notify_reviewer(
              ctx,
              "[yunomi] tab closed " +
              ctx.filename +
              " tab=" +
              tab_id +
              " active=" +
              ctx.active_tabs.length().to_string(),
            ))
          }
          _ =>
            log_session_event(
              "close notify superseded file=\{ctx.filename} tab=\{tab_id}",
            )
        }
      },
      close_notify_grace_ms,
    ),
  )
}

///|
fn handle_session_close(ctx : ServerContext, body : String) -> Unit {
  if ctx.finished && exit_held_id.val.length() == 0 {
    log_session_event("ignored close for finished context file=\{ctx.filename}")
    return
  }
  let tab_id = json_parse_string("tabId", body)
  let instance_id = json_parse_string("instanceId", body)
  let draft = json_parse_string("draft", body)
  if tab_id.length() == 0 || instance_id.length() == 0 {
    log_session_event("ignored close missing id file=\{ctx.filename}")
    return
  }
  match ctx.active_tab_instances.get(tab_id) {
    Some(active_instance) =>
      if active_instance != instance_id {
        log_session_event(
          "ignored stale close file=\{ctx.filename} tab=\{tab_id} active_instance=\{active_instance} close_instance=\{instance_id}",
        )
        return
      }
    None => {
      log_session_event(
        "ignored unknown close file=\{ctx.filename} tab=\{tab_id} instance=\{instance_id}",
      )
      return
    }
  }
  ignore(ctx.active_tab_instances.remove(tab_id))
  remove_active_tab(ctx, tab_id)
  log_session_event(
    "close file=\{ctx.filename} tab=\{tab_id} instance=\{instance_id} active=\{ctx.active_tabs.length()} draft_len=\{draft.length()}",
  )
  if exit_held_id.val.length() > 0 {
    schedule_held_exit()
    return
  }
  if json_parse_string("submitted", body) == "true" {
    // The tab closed itself after submitting; there is nothing to report.
    return
  }
  schedule_close_notify(ctx, tab_id)
  // Closing or navigating away only unregisters the tab. The browser has
  // already persisted this draft to localStorage; only an explicit /exit
  // request from the Submit Review dialog may finalize or stop the server.
}

///|
/// Handle video timeline SSE endpoint
fn handle_video_timeline(
  ctx : ServerContext,
  url : String,
  res : JsValue,
) -> Unit {
  let video_path = parse_query_param(url, "path")
  let scene_str = parse_query_param(url, "scene")
  // Security: prevent path traversal
  if video_path.contains("..") {
    res_write_head(res, 400, "text/plain")
    res_end(res, "Invalid path")
    return
  }
  // Security: resolve and constrain to base_dir (same as serve_static_file)
  let base_dir = path_dirname(ctx.file_path)
  let resolved_video = path_resolve(path_join(base_dir, video_path))
  let resolved_base = path_resolve(base_dir)
  if !@core.is_path_under(resolved_base, resolved_video) {
    res_write_head(res, 403, "text/plain")
    res_end(res, "Forbidden")
    return
  }
  // Use resolved path from here
  let video_path = resolved_video
  if !exists_sync(video_path) {
    res_write_head(res, 404, "text/plain")
    res_end(res, "File not found")
    return
  }
  let ffmpeg = resolve_command("ffmpeg")
  if ffmpeg.length() == 0 {
    res_write_head(res, 500, "text/plain")
    res_end(res, "ffmpeg not available")
    return
  }
  // Setup SSE response
  setup_sse(res)
  let tmp_dir = make_temp_dir()
  // Extract first frame
  let first_frame = path_join(tmp_dir, "first_frame.jpg")
  ignore(
    spawn_sync_stdout(
      ffmpeg,
      "[\"-y\", \"-i\", " +
      json_encode_value(video_path) +
      ", \"-vf\", \"scale=160:-1\", \"-vframes\", \"1\", \"-q:v\", \"5\", " +
      json_encode_value(first_frame) +
      "]",
    ),
  )
  // Send first frame
  if exists_sync(first_frame) {
    let b64 = read_file_base64(first_frame)
    if b64.length() > 0 {
      sse_send(
        res,
        "message",
        "{\"type\":\"thumbnail\",\"time\":0,\"index\":0,\"data\":\"data:image/jpeg;base64," +
        b64 +
        "\"}",
      )
    }
  }
  // Scene detection with ffmpeg
  let scene_threshold = if scene_str.length() > 0 { scene_str } else { "0.01" }
  let ffmpeg_proc = spawn_async(
    ffmpeg,
    "[\"-i\", " +
    json_encode_value(video_path) +
    ", \"-vf\", \"select='gt(scene," +
    scene_threshold +
    ")',showinfo,scale=160:-1\", \"-fps_mode\", \"vfr\", \"-q:v\", \"5\", " +
    json_encode_value(path_join(tmp_dir, "scene_%04d.jpg")) +
    "]",
  )
  on_spawn_close_with_stderr(ffmpeg_proc, fn(_code, stderr) {
    // Parse actual timestamps from ffmpeg showinfo output
    let timestamps = parse_showinfo_timestamps(stderr)
    // Read and sort scene files to ensure correct order
    let files = readdir_sync(tmp_dir)
    let scene_files : Array[String] = []
    for file in files {
      if file.has_prefix("scene_") && file.has_suffix(".jpg") {
        scene_files.push(file)
      }
    }
    let sorted_files = sort_strings(FixedArray::from_array(scene_files))
    // Send scene thumbnails with correct timestamps
    let mut scene_idx = 0
    for file in sorted_files {
      let fpath = path_join(tmp_dir, file)
      let b64 = read_file_base64(fpath)
      if b64.length() > 0 {
        // Use actual timestamp from showinfo if available, otherwise estimate
        let time_val = if scene_idx < timestamps.length() {
          timestamps[scene_idx]
        } else {
          (scene_idx + 1).to_double()
        }
        sse_send(
          res,
          "message",
          "{\"type\":\"thumbnail\",\"time\":" +
          time_val.to_string() +
          ",\"index\":" +
          (scene_idx + 1).to_string() +
          ",\"data\":\"data:image/jpeg;base64," +
          b64 +
          "\"}",
        )
        scene_idx = scene_idx + 1
      }
    }
    // Send completion
    sse_send(
      res,
      "message",
      "{\"type\":\"complete\",\"total\":" + scene_idx.to_string() + "}",
    )
    res_end(res, "")
    // Cleanup
    rm_dir_recursive(tmp_dir)
  })
  on_spawn_error(ffmpeg_proc, fn() {
    sse_send(res, "message", "{\"type\":\"complete\",\"total\":1}")
    res_end(res, "")
    rm_dir_recursive(tmp_dir)
  })
}

///|
fn external_review_images(review_path : String, body : String) -> String {
  let directory = path_dirname(review_path)
  let refs = json_parse_comments(body).map(fn(c) {
    if c.length() > 4 && c[4].length() > 0 {
      save_review_image(directory, gen_instance_id() + "." + extract_base64_ext(c[4]), c[4])
    } else { "" }
  })
  let summary_refs = json_parse_images(body).map(fn(img) {
    save_review_image(directory, gen_instance_id() + "." + extract_base64_ext(img), img)
  })
  json_with_comment_image_paths(body, [], refs, summary_refs~)
}
