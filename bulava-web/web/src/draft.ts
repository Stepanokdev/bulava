import type { Attachment } from "../../shared/types.ts";

export interface Draft { text: string; files: Attachment[]; /** Fixed until the message leaves, so sending twice is one message. */ id: string; chat: string }
export const fresh = (chat?: string): Draft => ({ text: "", files: [], id: crypto.randomUUID(), chat: chat ?? crypto.randomUUID() });
export const stored = (slot: string): Draft | null => { try { const d = JSON.parse(localStorage.getItem(`draft:${slot}`) ?? ""); if (d?.id && d.chat) return d; } catch { /* none kept */ } return null; };
export const load = (slot: string, chat?: string): Draft => stored(slot) ?? fresh(chat);
export const keep = (slot: string, d: Draft) => { try { if (d.text || d.files.length) localStorage.setItem(`draft:${slot}`, JSON.stringify(d)); else localStorage.removeItem(`draft:${slot}`); } catch { /* storage is full or off */ } };
/** Where a draft is kept: by chat, or by project until the chat exists. */
export const slotOf = (project: string, chat?: string) => chat ?? `p:${project}`;

const open = new Map<string, (text: string, id: string) => boolean>();
/** The field that shows this draft takes added words itself, as they are at that moment. */
export function onAdded(slot: string, take: (text: string, id: string) => boolean): () => void {
  open.set(slot, take);
  return () => { if (open.get(slot) === take) open.delete(slot); };
}
export const added = (d: Draft, text: string): Draft => ({ ...d, text: d.text.trim() ? `${d.text.trimEnd()}\n${text}` : text });
/**
 * Adds to the draft with this id wherever it is now: on the screen, or put away while another chat is open. False when another
 * draft has taken its place, as after sending it from a second tab. An empty draft is not kept, so nothing kept is still the same one.
 */
export function addToDraft(slot: string, id: string, text: string): boolean {
  const take = open.get(slot);
  if (take) return take(text, id);
  const d = stored(slot) ?? { ...fresh(slot.startsWith("p:") ? undefined : slot), id };
  if (d.id !== id) return false;
  keep(slot, added(d, text));
  return true;
}
