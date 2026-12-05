import { useEffect, useState } from "react";
import {
  api,
  type HarnessRow,
  type PlatformCapabilities,
  type UiSnapshot,
  withMinSpinner,
} from "../ipc";

type Tab = "agents" | "general" | "shortcuts" | "capabilities";

function readTab(): Tab {
  const params = new URLSearchParams(window.location.search);
  const t = params.get("tab");
  if (t === "agents" || t === "general" || t === "shortcuts" || t === "capabilities") {
    return t;
  }
  return "agents";
}

export function SettingsWindow() {
  const [tab, setTab] = useState<Tab>(readTab);
  const [harnesses, setHarnesses] = useState<HarnessRow[]>([]);
  const [caps, setCaps] = useState<PlatformCapabilities | null>(null);
  const [snap, setSnap] = useState<UiSnapshot | null>(null);
  const [busyId, setBusyId] = useState<string | null>(null);
  const [statusMessage, setStatusMessage] = useState<string | null>(null);

  useEffect(() => {
    void api.listHarnesses().then(setHarnesses);
    void api.getCapabilities().then(setCaps);
    void api.getState().then(setSnap);
    const onPop = () => setTab(readTab());
    window.addEventListener("popstate", onPop);
    return () => window.removeEventListener("popstate", onPop);
  }, []);

  function navigateTab(next: Tab, ev: React.MouseEvent<HTMLAnchorElement>) {
    if (ev.metaKey || ev.ctrlKey || ev.shiftKey || ev.altKey) {
      return;
    }
    ev.preventDefault();
    const url = new URL(window.location.href);
    url.searchParams.set("surface", "settings");
    url.searchParams.set("tab", next);
    window.history.pushState(null, "", url.toString());
    setTab(next);
  }

  async function toggleHarness(row: HarnessRow) {
    setBusyId(row.id);
    setStatusMessage(null);
    try {
      const updated = await withMinSpinner(() =>
        row.status === "installed" ? api.uninstallHarness(row.id) : api.installHarness(row.id)
      );
      setHarnesses(updated);
      setStatusMessage(row.status === "installed" ? `Disconnected ${row.name}` : `Connected ${row.name}`);
    } catch (err) {
      setStatusMessage(String(err));
    } finally {
      setBusyId(null);
    }
  }

  function tabHref(t: Tab) {
    const url = new URL(window.location.href);
    url.searchParams.set("surface", "settings");
    url.searchParams.set("tab", t);
    return url.pathname + url.search;
  }

  return (
    <div className="settings-shell">
      <nav className="settings-nav" aria-label="Settings sections">
        <a href={tabHref("agents")} aria-current={tab === "agents" ? "page" : undefined} onClick={(e) => navigateTab("agents", e)}>
          Agents
        </a>
        <a href={tabHref("general")} aria-current={tab === "general" ? "page" : undefined} onClick={(e) => navigateTab("general", e)}>
          General
        </a>
        <a href={tabHref("shortcuts")} aria-current={tab === "shortcuts" ? "page" : undefined} onClick={(e) => navigateTab("shortcuts", e)}>
          Shortcuts
        </a>
        <a href={tabHref("capabilities")} aria-current={tab === "capabilities" ? "page" : undefined} onClick={(e) => navigateTab("capabilities", e)}>
          Platform
        </a>
      </nav>

      <main className="settings-content">
        {tab === "agents" && (
          <section aria-labelledby="agents-heading">
            <h1 id="agents-heading" style={{ marginTop: 0 }}>
              Connected Agents
            </h1>
            <p style={{ color: "var(--muted)" }}>
              Local MCP server listening at{" "}
              <code translate="no">{snap?.mcpUrl ?? "http://127.0.0.1/mcp"}</code>.
            </p>
            {statusMessage && (
              <p role="status" aria-live="polite" style={{ color: "var(--ok)" }}>
                {statusMessage}
              </p>
            )}
            {harnesses.map((row) => {
              const isInstalled = row.status === "installed";
              const isBusy = busyId === row.id;
              return (
                <div key={row.id} className="card-row">
                  <div style={{ minWidth: 0 }}>
                    <div style={{ fontWeight: 600 }}>{row.name}</div>
                    <div className="clip-text" title={row.configPath} style={{ fontSize: 12, color: "var(--muted)" }}>
                      {row.configPath}
                    </div>
                  </div>
                  <div style={{ display: "flex", alignItems: "center", gap: 8 }}>
                    <span className={isInstalled ? "badge ok" : "badge"}>
                      {isInstalled ? "Connected" : "Not connected"}
                    </span>
                    <button
                      type="button"
                      className={isInstalled ? "" : "primary"}
                      disabled={isBusy}
                      onClick={() => void toggleHarness(row)}
                      aria-label={isInstalled ? `Disconnect ${row.name}` : `Connect ${row.name}`}
                    >
                      <span className={isBusy ? "btn-label hidden-for-spinner" : "btn-label"}>
                        {isInstalled ? "Disconnect" : "Connect"}
                      </span>
                      {isBusy && <span className="btn-spinner" aria-hidden="true" />}
                    </button>
                  </div>
                </div>
              );
            })}
          </section>
        )}

        {tab === "general" && (
          <section aria-labelledby="general-heading">
            <h1 id="general-heading" style={{ marginTop: 0 }}>
              General
            </h1>
            <div className="card-row">
              <div>
                <div style={{ fontWeight: 600 }}>Start annotation session</div>
                <div style={{ fontSize: 12, color: "var(--muted)" }}>
                  Opens the floating HUD on your desktop.
                </div>
              </div>
              <button type="button" className="primary" onClick={() => void api.startLocalSession()}>
                Start Session
              </button>
            </div>
          </section>
        )}

        {tab === "shortcuts" && (
          <section aria-labelledby="shortcuts-heading">
            <h1 id="shortcuts-heading" style={{ marginTop: 0 }}>
              Shortcuts
            </h1>
            <div className="card-row">
              <span>Annotate mode</span>
              <code>A</code>
            </div>
            <div className="card-row">
              <span>Draw mode</span>
              <code>D</code>
            </div>
            <div className="card-row">
              <span>Record mode</span>
              <code>R</code>
            </div>
            <div className="card-row">
              <span>Pause or resume</span>
              <code>Space</code>
            </div>
            <div className="card-row">
              <span>Send feedback</span>
              <code>Ctrl&nbsp;+&nbsp;Enter</code>
            </div>
          </section>
        )}

        {tab === "capabilities" && caps && (
          <section aria-labelledby="caps-heading">
            <h1 id="caps-heading" style={{ marginTop: 0 }}>
              Platform Capabilities ({caps.os} / {caps.displayServer})
            </h1>
            {(() => {
              const rows: Array<[string, boolean]> = [
                ["Accessibility element picking", caps.accessibilityPicking],
                ["Window stack tracking", caps.windowStackTracking],
                ["Non-activating overlays", caps.nonActivatingOverlays],
                ["Click-through passthrough", caps.clickThroughPassthrough],
                ["Scroll forwarding", caps.scrollForwarding],
                ["Capture self-exclusion", caps.captureSelfExclusion],
                ["Hardware video encoding", caps.hardwareVideoEncoding],
                ["Wired iPhone USB capture", caps.wiredIphoneCapture],
                ["Chromium cookie import", caps.chromiumCookieImport],
              ];
              return rows.map(([label, supported]) => (
                <div key={label} className="card-row">
                  <span>{label}</span>
                  <span className={supported ? "badge ok" : "badge warn"}>
                    {supported ? "Supported" : "Limited"}
                  </span>
                </div>
              ));
            })()}
            {caps.notes.map((note, idx) => (
              <p key={idx} style={{ fontSize: 13, color: "var(--muted)" }}>
                {note}
              </p>
            ))}
          </section>
        )}
      </main>
    </div>
  );
}
