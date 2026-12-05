/**
 * Hosts the shared Excalidraw + wireframe canvas bundle (`Sources/TildeUI/DrawingWeb/draw.html`),
 * copied into `public/drawing/` by `npm run sync-drawing`, so macOS, Windows, and Linux share
 * one drawing engine.
 */
export function DrawingSurface() {
  return (
    <iframe
      title="Tilde drawing canvas"
      src="/drawing/draw.html"
      style={{
        width: "100%",
        height: "100%",
        border: 0,
        background: "transparent",
      }}
    />
  );
}
