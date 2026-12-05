import React, { useEffect, useState } from "react";
import { createRoot } from "react-dom/client";
import "./styles.css";
import { HudBar } from "./components/HudBar";
import { SettingsWindow } from "./components/SettingsWindow";
import { OverlaySurface } from "./components/OverlaySurface";
import { DrawingSurface } from "./components/DrawingSurface";
import { CommentBox } from "./components/CommentBox";
import { PreviewCard } from "./components/PreviewCard";
import { BrowserWindow } from "./components/BrowserWindow";

type Surface = "hud" | "settings" | "overlay" | "drawing" | "comment" | "preview" | "browser";

function readSurface(): Surface {
  const params = new URLSearchParams(window.location.search);
  const s = params.get("surface");
  if (
    s === "hud" ||
    s === "settings" ||
    s === "overlay" ||
    s === "drawing" ||
    s === "comment" ||
    s === "preview" ||
    s === "browser"
  ) {
    return s;
  }
  return "settings";
}

function App() {
  const [surface, setSurface] = useState<Surface>(readSurface);

  useEffect(() => {
    const onPop = () => setSurface(readSurface());
    window.addEventListener("popstate", onPop);
    return () => window.removeEventListener("popstate", onPop);
  }, []);

  useEffect(() => {
    const transparent = surface === "hud" || surface === "overlay" || surface === "drawing";
    document.body.classList.toggle("transparent-surface", transparent);
    const titles: Record<Surface, string> = {
      hud: "Tilde HUD",
      settings: "Tilde Settings",
      overlay: "Tilde Overlay",
      drawing: "Tilde Drawing",
      comment: "Tilde Comment",
      preview: "Tilde Preview",
      browser: "Tilde Browser",
    };
    document.title = titles[surface];
  }, [surface]);

  switch (surface) {
    case "hud":
      return <HudBar />;
    case "overlay":
      return <OverlaySurface />;
    case "drawing":
      return <DrawingSurface />;
    case "comment":
      return <CommentBox />;
    case "preview":
      return <PreviewCard />;
    case "browser":
      return <BrowserWindow />;
    case "settings":
    default:
      return <SettingsWindow />;
  }
}

const rootElement = document.getElementById("root");
if (rootElement) {
  createRoot(rootElement).render(
    <React.StrictMode>
      <App />
    </React.StrictMode>
  );
}
