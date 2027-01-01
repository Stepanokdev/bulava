import { useCallback, useEffect, useState, type FormEvent } from "react";
import type { Access, SignInStep } from "../../shared/types.ts";
import { ApiError, api } from "./api.ts";
import { answer, dialogFault } from "./Login.tsx";
import { errorText } from "./words.ts";

const when = (at: number) => new Date(at).toLocaleString("en", { day: "numeric", month: "short", hour: "2-digit", minute: "2-digit", hour12: false });

/** Who can come in, and who is in now. */
export function AccessFields({ signedOut }: { signedOut(): void }) {
  const [access, setAccess] = useState<Access | null>(null);
  const [adding, setAdding] = useState(false), [password, setPassword] = useState(""), [busy, setBusy] = useState(false);
  const [error, setError] = useState(""), [sure, setSure] = useState("");
  const load = useCallback(() => api<Access>("GET", "/access").then(setAccess, (e) => setError(errorText(e))), []);
  useEffect(() => { void load(); }, [load]);
  const act = async (work: () => Promise<unknown>) => { setBusy(true); setError(""); try { await work(); await load(); } catch (e) { setError(errorText(e)); } finally { setBusy(false); setSure(""); } };
  const add = async (e: FormEvent) => {
    e.preventDefault(); setBusy(true); setError("");
    try {
      const step = await api<SignInStep>("POST", "/access/start", { password });
      await answer(step, { signIn: "", add: "/access/add" });
      setAdding(false); setPassword(""); await load();
    } catch (x) { setError(x instanceof ApiError ? errorText(x) : dialogFault(x)?.replace(" Sign in with it.", "") ?? "The passkey was not saved."); }
    finally { setBusy(false); }
  };
  if (!access) return error ? <p className="fault" role="alert">{error}</p> : null;
  return (
    <div className="access">
      <h3>Passkeys</h3>
      <ul>{access.passkeys.map((k) => <li key={k.id}>
        <span>{k.name}<small>{k.synced ? "Synced between your devices" : "Only on that device"}, {k.usedAt ? `last used ${when(k.usedAt)}` : `added ${when(k.createdAt)}`}</small>
          {sure === k.id && <small>Browsers that signed in with it will be signed out.</small>}</span>
        {access.passkeys.length > 1 && (sure === k.id
          ? <button type="button" className="button bad" disabled={busy} onClick={() => act(() => api("DELETE", `/access/passkeys/${k.id}`))}>Remove</button>
          : <button type="button" className="button quiet" aria-label={`Remove ${k.name}`} onClick={() => setSure(k.id)}>Remove…</button>)}
      </li>)}</ul>
      {adding ? <form onSubmit={add}>
        <input type="text" autoComplete="username" value="bulava" readOnly hidden />
        <label className="field">Your password<input type="password" required autoFocus autoComplete="current-password" value={password} onChange={(e) => setPassword(e.target.value)} /></label>
        <div className="buttons"><button type="submit" className="button" disabled={busy}>Continue</button><button type="button" className="button quiet" onClick={() => { setAdding(false); setPassword(""); setError(""); }}>Cancel</button></div>
      </form> : <div className="buttons"><button type="button" className="button" onClick={() => setAdding(true)}>Add a passkey</button></div>}
      {error && <p className="fault" role="alert">{error}</p>}
      <h3>Signed in now</h3>
      <ul>{access.sessions.map((s) => <li key={s.id}><span>{s.name}<small>{s.current ? "This browser" : `Last seen ${when(s.seenAt)}`}, since {when(s.createdAt)}</small></span></li>)}</ul>
      <div className="buttons">{sure === "all"
        ? <><button type="button" className="button bad" disabled={busy} onClick={() => void act(async () => { await api("POST", "/access/sign-out", {}); signedOut(); })}>Sign out everywhere, here too</button><button type="button" className="button quiet" onClick={() => setSure("")}>Cancel</button></>
        : <button type="button" className="button" onClick={() => setSure("all")}>Sign out everywhere…</button>}</div>
    </div>
  );
}
