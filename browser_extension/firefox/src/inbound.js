// Per-request isolation for inbound envelopes: each envelope is handed to
// receive() independently, never chained onto the previous one. Sequence
// bookkeeping inside receive() runs in its synchronous prefix, so validation
// order is preserved, but a hung executor operation (e.g. an upload fetch that
// wedges past the broker deadline) can no longer starve later operations such
// as browser_detach.
export function dispatchInbound(receive, onError = () => {}) {
  return message => { receive(message).catch(onError); };
}
