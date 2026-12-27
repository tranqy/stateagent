import {ERROR_CODES, fault, parsePhoenixFrame, plainObject} from "./protocol.js";

export const DEFAULT_TRANSPORT = Object.freeze({socketPath: "/browser/socket", topic: "browser:host", event: "envelope", artifactPath: "/browser/artifacts"});
export const UPLOAD_ABORT_MARGIN_MS = 500;
// The server ends the channel with these; the socket itself stays open.
const END_EVENTS = new Set(["fenced", "phx_close", "phx_error"]);

export class PhoenixTransport {
  constructor({baseUrl, auth, config = {}, WebSocketClass = WebSocket, fetchFn = (...args) => fetch(...args)}) {
    this.baseUrl = new URL(baseUrl);
    this.auth = auth;
    this.config = {...DEFAULT_TRANSPORT, ...config};
    this.WebSocketClass = WebSocketClass;
    this.fetchFn = fetchFn;
    this.ref = 0;
    this.pending = new Map();
    this.sent = new Map();
  }

  connect(hello, onEnvelope) {
    return new Promise((resolve, reject) => {
      const socketUrl = new URL(`${this.config.socketPath}/websocket`, this.baseUrl);
      socketUrl.protocol = socketUrl.protocol === "https:" ? "wss:" : "ws:";
      socketUrl.searchParams.set("vsn", "2.0.0");
      this.socket = new this.WebSocketClass(socketUrl.toString());
      this.onEnvelope = onEnvelope;
      this.socket.addEventListener("open", () => {
        const ref = this.nextRef();
        this.joinRef = ref;
        this.pending.set(ref, {resolve, reject});
        // Request URLs reach proxy and access logs, so authentication travels in the
        // join payload. It stays beside the hello, never inside the envelope.
        this.sendFrame([ref, ref, this.config.topic, "phx_join", {auth: this.authParams(), hello}]);
        this.heartbeatTimer = setInterval(() => { try { this.sendFrame([null, this.nextRef(), "phoenix", "heartbeat", {}]); } catch (_error) {} }, 30000);
        this.heartbeatTimer?.unref?.();
      });
      this.socket.addEventListener("message", event => { try { this.receive(parsePhoenixFrame(event.data)); } catch (error) { if(this.onProtocolError) this.onProtocolError(error); else this.socket.close(1002,"malformed frame"); } });
      this.socket.addEventListener("error", () => reject(fault("disconnected")));
      this.socket.addEventListener("close", () => {
        this.settle();
        this.onClose?.();
      });
    });
  }

  authParams() {
    if (this.auth.credential && this.auth.hostId) return {host_id: this.auth.hostId, credential: this.auth.credential};
    return {pairing_code: this.auth.pairingCode};
  }

  setCloseHandler(handler) { this.onClose = handler; }
  setProtocolErrorHandler(handler) { this.onProtocolError = handler; }
  setEndHandler(handler) { this.onEnd = handler; }
  setRejectedHandler(handler) { this.onRejected = handler; }
  sendEnvelope(value) {
    const ref = this.nextRef();
    this.sent.set(ref, value);
    this.sendFrame([this.joinRef, ref, this.config.topic, this.config.event, value]);
  }
  close() { this.settle(); this.socket?.close(1000, "disconnect"); }
  settle() {
    clearInterval(this.heartbeatTimer);
    for (const pending of this.pending.values()) pending.reject(fault("disconnected"));
    this.pending.clear(); this.sent.clear();
  }

  async uploadScreenshot(descriptor, blob, dimensions) {
    const remaining = descriptor.deadline_ms - Date.now();
    if (remaining <= UPLOAD_ABORT_MARGIN_MS) throw fault("timed_out");
    if (blob.size > descriptor.max_bytes) throw fault("artifact_too_large", {max_bytes: descriptor.max_bytes, byte_size: blob.size});
    const controller = new AbortController();
    // Abort marginally before the artifact deadline: the broker discards
    // responses arriving at/after its own deadline, so an abort racing the
    // deadline exactly yields a discarded stale response instead of a
    // structured timed_out the agent can act on.
    const timer = setTimeout(() => controller.abort(), remaining - UPLOAD_ABORT_MARGIN_MS);
    try {
      const response = await this.fetchFn(new URL(`${this.config.artifactPath}/${encodeURIComponent(descriptor.upload_id)}`, this.baseUrl), {
        method: "PUT",
        headers: {
          "Authorization": `Bearer ${this.auth.credential}`,
          "X-Artifact-Grant-Ref": descriptor.grant_ref,
          "Content-Type": blob.type,
          "X-Image-Width": String(dimensions.width),
          "X-Image-Height": String(dimensions.height)
        },
        body: blob, signal:controller.signal,
        // A redirect would hand the screenshot to a server the user did not choose.
        redirect: "error"
      });
      if (!response.ok) throw fault(response.status === 413 ? "artifact_too_large" : "unavailable", {http_status: response.status});
      const receipt = (await response.json())?.artifact_receipt;
      if (!plainObject(receipt)) throw fault("malformed_message");
      return receipt;
    } catch (error) { if (controller.signal.aborted) throw fault("timed_out"); throw error; } finally { clearTimeout(timer); }
  }

  receive([_joinRef, ref, topic, event, payload]) {
    if (topic !== this.config.topic) return;
    if (event === "phx_reply" && this.pending.has(ref)) {
      const pending = this.pending.get(ref);
      this.pending.delete(ref);
      if (payload.status === "ok") pending.resolve(payload.response);
      else { pending.reject(this.replyFault(payload)); this.close(); }
    } else if (event === "phx_reply" && this.sent.has(ref)) {
      const value = this.sent.get(ref);
      this.sent.delete(ref);
      if (payload.status !== "ok") this.onRejected?.(payload.response?.code, value);
    } else if (END_EVENTS.has(event)) {
      this.onEnd?.(event);
      this.close();
    } else if (event === this.config.event) {
      this.onEnvelope?.(payload);
    }
  }

  replyFault(payload) {
    const response = payload?.response;
    const reason = typeof response === "string" ? response : response?.reason ?? payload?.reason;
    if (typeof reason !== "string" || reason === "") return fault("unavailable");
    return ERROR_CODES.has(reason) ? fault(reason) : fault("unavailable", {server_reason: reason});
  }

  nextRef() { this.ref += 1; return String(this.ref); }
  sendFrame(frame) { this.socket.send(JSON.stringify(frame)); }
}
