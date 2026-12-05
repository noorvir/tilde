import { useState } from "react";

export function BrowserWindow() {
  const params = new URLSearchParams(window.location.search);
  const initialUrl = params.get("url") ?? "http://localhost:3000";
  const [address, setAddress] = useState(initialUrl);
  const [currentUrl, setCurrentUrl] = useState(initialUrl);

  function go(ev: React.FormEvent) {
    ev.preventDefault();
    const trimmed = address.trim();
    if (!trimmed) {
      return;
    }

    const hasScheme = trimmed.startsWith("http://") || trimmed.startsWith("https://");
    const normalized = hasScheme ? trimmed : `https://${trimmed}`;

    setCurrentUrl(normalized);
    const url = new URL(window.location.href);
    url.searchParams.set("surface", "browser");
    url.searchParams.set("url", normalized);
    window.history.replaceState(null, "", url.toString());
  }

  return (
    <div style={{ display: "flex", flexDirection: "column", height: "100%", padding: 8, gap: 8 }}>
      <form onSubmit={go} style={{ display: "flex", gap: 8 }}>
        <label htmlFor="browser-url" className="sr-only">
          Page URL
        </label>
        <input
          id="browser-url"
          type="text"
          inputMode="url"
          spellCheck={false}
          autoComplete="off"
          value={address}
          onChange={(e) => setAddress(e.target.value)}
          placeholder="http://localhost:3000"
          style={{
            flex: 1,
            background: "var(--surface)",
            border: "1px solid var(--border)",
            borderRadius: "var(--radius-ctrl)",
            padding: "6px 10px",
          }}
        />
        <button type="submit" className="primary">
          Open
        </button>
      </form>
      <iframe
        title="Tilde embedded page"
        src={currentUrl}
        style={{
          flex: 1,
          border: "1px solid var(--border)",
          borderRadius: 10,
          background: "#ffffff",
        }}
      />
    </div>
  );
}
