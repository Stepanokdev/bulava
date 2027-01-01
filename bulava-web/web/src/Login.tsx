import { useState, type FormEvent } from "react";
import { startAuthentication, startRegistration } from "@simplewebauthn/browser";
import { CircleAlert, KeyRound } from "lucide-react";
import type { SignInStep } from "../../shared/types.ts";
import { ApiError, api } from "./api.ts";
import { errorText } from "./words.ts";

/** The secret of a one-time link. It stands after "#", which browsers never send, so no log on the way has it. */
export const invited = () => /^#passkey=([\w-]+)$/.exec(location.hash)?.[1] ?? "";

/** The browser's own dialog, then the server's word on it. */
export const answer = async (step: SignInStep, to: { signIn: string; add: string }) => {
  const response = step.kind === "add" ? await startRegistration({ optionsJSON: step.options }) : await startAuthentication({ optionsJSON: step.options });
  await api("POST", step.kind === "add" ? to.add : to.signIn, { ticket: step.ticket, response });
};
/** What went wrong in that dialog, or nothing when it was simply closed or timed out. */
export const dialogFault = (e: unknown): string | null => {
  const names = [(e as Error)?.name, ((e as Error)?.cause as Error | undefined)?.name];
  return names.includes("InvalidStateError") ? "This device already has a passkey for Bulava. Sign in with it." : names.includes("NotAllowedError") || names.includes("AbortError") ? null : e instanceof ApiError ? errorText(e) : "This browser could not use a passkey. Try another one.";
};

export function Login({ done }: { done(): void }) {
  const [invite, setInvite] = useState(invited);
  const [password, setPassword] = useState(""), [error, setError] = useState(""), [busy, setBusy] = useState(false);
  const [step, setStep] = useState<SignInStep | null>(null);
  const forget = () => { setInvite(""); history.replaceState(null, "", location.pathname); };
  const confirm = async (s: SignInStep) => {
    setBusy(true); setError("");
    try { await answer(s, { signIn: "/login/passkey", add: "/login/add" }); if (invite) forget(); done(); }
    catch (e) {
      const fault = dialogFault(e);
      if (fault === null) setError("Not confirmed.");
      else { setError(fault); setStep(null); if (!(e instanceof ApiError)) forget(); }
      setBusy(false);
    }
  };
  const submit = async (e: FormEvent) => {
    e.preventDefault(); setBusy(true); setError("");
    try { const s = await api<SignInStep>("POST", "/login", { password, invite }); setPassword(""); setStep(s); await confirm(s); }
    catch (x) {
      if (x instanceof ApiError && x.code === "invite") forget();
      setError(x instanceof ApiError && x.code === "password" ? "Wrong password." : x instanceof ApiError && x.code === "wait" ? `Too many attempts. Wait ${x.seconds} s.` : errorText(x)); setBusy(false);
    }
  };
  const fault = error && <p className="fault" role="alert"><CircleAlert />{error}</p>;
  return (
    <main className="login">
      {step ? <form onSubmit={(e) => { e.preventDefault(); void confirm(step); }}>
        <KeyRound className="key" /><h1>{step.kind === "add" ? "Add a passkey" : "Confirm it’s you"}</h1>
        <p className="hint">{step.kind === "add" ? "Your browser will offer to save it. From then on, signing in takes the password and this passkey." : "Use Touch ID, Face ID or the device you keep your passkey on."}</p>
        {fault}
        <button type="submit" className="button primary" disabled={busy}>{busy ? "Waiting for the passkey" : "Try again"}</button>
        <button type="button" className="button quiet" onClick={() => { setStep(null); setError(""); setBusy(false); }}>Back to the password</button>
      </form> : <form onSubmit={submit}>
        <img src="/mark.svg" alt="" width="52" height="52" /><h1>bulava</h1>
        {invite && <p className="hint">Enter your password to add a passkey on this device.</p>}
        <input type="text" autoComplete="username" value="bulava" readOnly hidden />
        <label className="field">Password<input type="password" autoComplete="current-password" autoFocus required value={password} onChange={(e) => setPassword(e.target.value)} /></label>
        {fault}
        <button type="submit" className="button primary" disabled={busy}>{invite ? "Continue" : "Sign in"}</button>
      </form>}
    </main>
  );
}
