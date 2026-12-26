// One number, two beats: 11 settles in on "eleven", then counts down to 2 and lands on "two". Every text, place, size,
// colour and time comes from the data; the times of the beats come from VoxClip.
let info = { fps: 30 }, data = {}, parts = [];

const clamp = x => Math.min(1, Math.max(0, x));
const easeOut = x => 1 - Math.pow(1 - clamp(x), 3);

function beat(b) {
  const box = document.createElement('div'), row = document.createElement('div');
  const number = document.createElement('div'), label = document.createElement('div');
  box.className = 'beat';
  box.style.left = `${data.place.left}px`;
  box.style.width = `${data.place.width}px`;
  box.style.top = `${data.place.top}px`;
  box.style.textShadow = `0 10px 36px ${data.colors.shadow}`;
  row.className = 'row';
  row.style.gap = `${data.place.gap}px`;
  number.className = 'number';
  number.style.fontSize = `${data.type.number}px`;
  number.style.color = data.colors.text;
  label.className = 'label';
  label.style.fontSize = `${data.type.label}px`;
  label.style.color = data.colors.text;
  label.style.paddingBottom = `${data.place.labelLift}px`;
  for (const text of b.label) {
    const part = document.createElement('div');
    part.textContent = text;
    label.appendChild(part);
  }
  row.append(number, label);
  box.appendChild(row);
  document.getElementById('front').appendChild(box);

  return { draw(t) {
    const shown = t >= b.start && t < b.end;
    box.style.visibility = shown ? 'visible' : 'hidden';
    if (!shown) return;
    // The movement: a number settling in (from = to) or a count (from > to) that lands as the word is heard, then rest.
    const p = easeOut((t - b.start) / b.move);
    const value = Math.round(b.from + (b.to - b.from) * p);
    number.textContent = String(value);
    if (b.from === b.to) {
      number.style.transform = `scale(${data.land.scale + (1 - data.land.scale) * p})`;
      box.style.opacity = data.land.opacity + (1 - data.land.opacity) * p;
    } else {
      number.style.color = p >= 1 ? data.colors.accent : data.colors.text;
      box.style.opacity = 1;
    }
    // It rests, and leaves only at the end of the last beat.
    if (b.leaves) box.style.opacity = Math.min(Number(box.style.opacity), clamp((b.end - t) / data.leave));
  } };
}

window.scene = {
  ready: document.fonts.load(`100px Anton`),
  async init(d, i) {
    data = d; info = i;
    parts = d.beats.map(beat);
  },
  async seek(frame) {
    const t = frame / info.fps;
    for (const part of parts) part.draw(t);
  },
};
