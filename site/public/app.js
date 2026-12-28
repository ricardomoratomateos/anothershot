const BACKDROPS = ['graphite', 'lagoon', 'dusk', 'iris'];
const DEPTH = 9;
const SHRINK = 0.62;

const stack = document.querySelector('.stack');
let taken = 0;

function place(shot, level) {
  shot.style.transform = `scale(${SHRINK ** level})`;
  shot.style.opacity = level < 0 ? '0' : '1';
}

function newShot(index) {
  const shot = document.createElement('span');
  shot.className = `shot ${BACKDROPS[((index % 4) + 4) % 4]}`;
  return shot;
}

const settle = () => [...stack.children].forEach(place);

for (let level = 0; level < DEPTH; level += 1) stack.append(newShot(level));
settle();

/* One more shot: everything on screen becomes the picture inside the next one. */
stack.addEventListener('click', () => {
  taken += 1;
  const shot = newShot(-taken);
  place(shot, -1);
  stack.prepend(shot);
  shot.getBoundingClientRect();
  settle();
  if (stack.children.length > DEPTH) stack.lastElementChild.remove();
});

const compare = document.querySelector('.compare');
compare.querySelector('input').addEventListener('input', ({ target }) => compare.style.setProperty('--at', `${target.value}%`));

const dots = [...document.querySelectorAll('[data-backdrop]')];
dots.forEach((dot) => dot.addEventListener('click', () => {
  compare.querySelector('.after').src = `/img/${dot.dataset.backdrop}.webp`;
  dots.forEach((other) => other.setAttribute('aria-pressed', String(other === dot)));
}));

const copy = document.querySelector('.copy');
copy.addEventListener('click', async () => {
  try {
    await navigator.clipboard.writeText(document.querySelector('.command code').textContent);
    copy.textContent = 'Copied';
  } catch {
    getSelection().selectAllChildren(document.querySelector('.command code'));
    copy.textContent = 'Press ⌘C';
  }
  setTimeout(() => { copy.textContent = 'Copy'; }, 2000);
});

/* The demo plays while it is on screen, unless the visitor asked for less motion. */
if (!matchMedia('(prefers-reduced-motion: reduce)').matches) {
  const demo = document.querySelector('.demo');
  new IntersectionObserver(([entry]) => {
    if (entry.isIntersecting) demo.play().catch(() => {});
    else demo.pause();
  }, { threshold: 0.4 }).observe(demo);
}
