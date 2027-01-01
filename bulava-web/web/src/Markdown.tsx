import { memo, useRef, useState, type ComponentProps } from "react";
import ReactMarkdown from "react-markdown";
import remarkGfm from "remark-gfm";
import rehypeHighlight from "rehype-highlight";
import { Check, Copy } from "lucide-react";

function Pre(props: ComponentProps<"pre">) {
  const ref = useRef<HTMLPreElement>(null);
  const [done, setDone] = useState(false);
  const copy = async () => { await navigator.clipboard.writeText(ref.current?.innerText ?? ""); setDone(true); setTimeout(() => setDone(false), 1600); };
  return <div className="code"><pre ref={ref} tabIndex={0}>{props.children}</pre><button type="button" className="icon" aria-label={done ? "Copied" : "Copy code"} onClick={copy}>{done ? <Check /> : <Copy />}</button></div>;
}

/** Raw HTML in an answer is not rendered: react-markdown drops it, and links leave the page. */
export const Markdown = memo(function Markdown({ text }: { text: string }) {
  return (
    <div className="prose">
      <ReactMarkdown remarkPlugins={[remarkGfm]} rehypePlugins={[[rehypeHighlight, { detect: false }]]} components={{
        pre: Pre,
        a: ({ href, children }) => <a href={href} target="_blank" rel="noreferrer noopener">{children}</a>,
        table: ({ children }) => <div className="table" tabIndex={0}><table>{children}</table></div>,
        img: ({ alt, src }) => <a href={typeof src === "string" ? src : undefined} target="_blank" rel="noreferrer noopener">{alt || "image"}</a>,
      }}>{text}</ReactMarkdown>
    </div>
  );
});
