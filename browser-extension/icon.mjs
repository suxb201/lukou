const COLORS = {
  ok: ["#3fb950", "#3fb950", "#3fb950"],
  wait: ["#484f58", "#d29922", "#3fb950"],
  bad: ["#f85149", "#484f58", "#484f58"],
  off: ["#484f58", "#484f58", "#484f58"],
};

export function renderIconImageData(size, state = "ok") {
  const canvas = new OffscreenCanvas(size, size);
  const ctx = canvas.getContext("2d");
  const s = size / 18;
  ctx.scale(s, s);
  ctx.fillStyle = "#161b22";
  ctx.strokeStyle = "rgba(255,255,255,0.22)";
  ctx.lineWidth = 0.9;
  ctx.beginPath();
  ctx.roundRect(3.6, 1.0, 10.8, 16.0, 3.8);
  ctx.fill();
  ctx.stroke();

  const palette = COLORS[state] || COLORS.off;
  [4.8, 9.0, 13.2].forEach((y, i) => {
    ctx.fillStyle = palette[i];
    ctx.beginPath();
    ctx.arc(9.0, y, 1.7, 0, Math.PI * 2);
    ctx.fill();
  });
  return ctx.getImageData(0, 0, size, size);
}
