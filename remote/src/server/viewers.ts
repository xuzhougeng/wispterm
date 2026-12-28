// Tells WispTerm whether anyone is looking at what it sends.
//
// Terminal output and layouts are by far most of a session's traffic, and with
// no viewer the relay throws them away. WispTerm streams until it is told
// otherwise, so a relay that never says anything loses nothing, and a WispTerm
// that does not know the message goes on as before.
//
// Used by the Node relay (`session.ts`) and the Worker (`worker_session.ts`).

export class ViewerNotice {
  private readonly sendToHost: (payload: string) => boolean;
  /** What the connected WispTerm goes by. */
  private told = true;

  constructor(sendToHost: (payload: string) => boolean) {
    this.sendToHost = sendToHost;
  }

  /** A new WispTerm connection: it streams until told otherwise. */
  hostAttached(watching: boolean): void {
    this.told = true;
    this.update(watching);
  }

  update(watching: boolean): void {
    if (watching === this.told) return;
    if (this.sendToHost(JSON.stringify({ type: "viewers", watching }))) this.told = watching;
  }
}
