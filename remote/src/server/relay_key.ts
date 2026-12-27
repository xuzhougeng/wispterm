// The relay key: who may use this relay at all.
//
// Without one, anybody who knows the address can connect two WispTerms through
// the relay and spend its traffic. With one, `/ws/wispterm` and
// `/ws/controller` answer 401 to a client that does not send it, before
// anything is upgraded or forwarded. The browser console is not asked for it:
// `/ws/browser` needs a login already.
//
// It says nothing about who may control whom. That is settled end to end by
// the pairing keys, which the relay never sees.
//
// No Node or Cloudflare API is used, so the Node relay (`upgrade.ts`) and the
// Worker (`../worker.ts`) share this file.

/** Shorter keys are refused: there is no limit on how often one may guess. */
export const RELAY_KEY_MIN_LEN = 16;
/** Matches `max_relay_key_len` in `src/remote_endpoint.zig`. */
export const RELAY_KEY_MAX_LEN = 256;

const SCHEME = "bearer ";

/** What is wrong with a configured key, or null. An unset or blank one means an open relay. */
export function relayKeyProblem(configured: string | undefined): string | null {
  const key = configured?.trim() ?? "";
  if (key === "") return null;
  if (key.length < RELAY_KEY_MIN_LEN || key.length > RELAY_KEY_MAX_LEN) {
    return `must be ${RELAY_KEY_MIN_LEN} to ${RELAY_KEY_MAX_LEN} characters long`;
  }
  // What the clients can put on a config line and in a header.
  if (!/^[!-~]+$/.test(key) || key.includes('"')) {
    return "must be printable ASCII without spaces or double quotes";
  }
  return null;
}

/** Whether a request with this `Authorization` header may use the relay. */
export function relayKeyAccepts(
  configured: string | undefined,
  authorization: string | null | undefined,
): boolean {
  const key = configured?.trim() ?? "";
  if (key === "") return true;
  // A key that no client could send does not leave the relay open.
  if (relayKeyProblem(key) !== null) return false;
  const header = authorization ?? "";
  if (header.slice(0, SCHEME.length).toLowerCase() !== SCHEME) return false;
  return sameText(header.slice(SCHEME.length).trim(), key);
}

/** Takes as long for any two texts of the same length. */
function sameText(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i += 1) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}
