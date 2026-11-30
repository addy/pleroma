export interface SseFrame { event: string; data: string }

const MAX_PENDING = 1024 * 1024;

/** Frames from a byte stream: CR, LF or CRLF line ends, ":" comment lines skipped, multi-line data joined with "\n", a frame split anywhere across chunks. A frame with no data line is ignored; a frame cut off by the end of the stream is dropped. Throws when 1 MiB of text arrives without a line end. */
export async function* readSse(body: ReadableStream<Uint8Array>): AsyncGenerator<SseFrame> {
  const dec = new TextDecoder();
  const reader = body.getReader();
  let buf = "";
  let event = "";
  let data: string[] = [];
  let has = false;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) return;
      buf += dec.decode(value, { stream: true });
      for (;;) {
        const nl = buf.search(/[\r\n]/);
        if (nl < 0) break;
        // A CR last in the buffer may be the first half of a CRLF: wait for the next chunk.
        if (buf[nl] === "\r" && nl === buf.length - 1) break;
        const line = buf.slice(0, nl);
        buf = buf.slice(buf[nl] === "\r" && buf[nl + 1] === "\n" ? nl + 2 : nl + 1);
        if (line === "") {
          if (has) yield { event, data: data.join("\n") };
          event = "";
          data = [];
          has = false;
        } else if (line[0] !== ":") {
          const c = line.indexOf(":");
          const field = c < 0 ? line : line.slice(0, c);
          let v = c < 0 ? "" : line.slice(c + 1);
          if (v[0] === " ") v = v.slice(1);
          if (field === "event") event = v;
          else if (field === "data") { data.push(v); has = true; }
        }
      }
      if (buf.length > MAX_PENDING) {
        buf = "";
        throw new Error("SSE line too long");
      }
    }
  } finally {
    // An early exit (break, return) must close the connection, not leave it dangling.
    await reader.cancel().catch(() => {});
    reader.releaseLock();
  }
}
