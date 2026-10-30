import * as THREE from 'three';
import { GLTFLoader } from 'three/addons/loaders/GLTFLoader.js';
import { OrbitControls } from 'three/addons/controls/OrbitControls.js';
import { clone as cloneSkeleton } from 'three/addons/utils/SkeletonUtils.js';
import scenePolicy from '../../extension/scene.js';

const canvas = document.getElementById('office3d');
const renderer = new THREE.WebGLRenderer({ canvas, antialias: true, alpha: false });
renderer.setPixelRatio(Math.min(devicePixelRatio || 1, 1.5));
renderer.setClearColor(0x18202b);
renderer.outputColorSpace = THREE.SRGBColorSpace;
const world = new THREE.Scene();
world.fog = new THREE.Fog(0x18202b, 32, 78);
world.add(new THREE.HemisphereLight(0xe6f2ff, 0x293523, 2.2));
const sun = new THREE.DirectionalLight(0xffffff, 1.8); sun.position.set(10, 18, 8); world.add(sun);
const camera = new THREE.PerspectiveCamera(48, 1, 0.1, 150); camera.position.set(14, 17, 22);
const controls = new OrbitControls(camera, canvas); controls.enableDamping = false; controls.maxPolarAngle = Math.PI * 0.48; controls.minDistance = 7; controls.maxDistance = 55; controls.target.set(5, 0, 3);

const bundleSrc = document.currentScript && document.currentScript.src || location.href;
const assetBase = new URL('assets/', bundleSrc);
const loader = new GLTFLoader();
let manifest = { models: {} };
let assets = scenePolicy.assetPlan(manifest), manifestLoaded = false;
const modelCache = new Map();
fetch(new URL('manifest.json', assetBase)).then((r) => r.ok ? r.json() : Promise.reject(new Error('manifest'))).then((x) => {
  manifest = x; assets = scenePolicy.assetPlan(manifest); manifestLoaded = true; modelCache.clear(); dirty = true;
  if (lastModel) { currentKey = ''; rebuild(lastModel); }
}).catch(() => {});
function loadModel(key) {
  if (modelCache.has(key)) return modelCache.get(key);
  if (!manifestLoaded || !assets[key]) return Promise.resolve(null);
  const request = new Promise((resolve) => loader.load(new URL(assets[key], assetBase).href, resolve, undefined, () => resolve(null)));
  modelCache.set(key, request); return request;
}

let activeState = { root: new THREE.Group(), mixers: [], pickables: [] }; world.add(activeState.root);
let currentKey = '', lastModel = null, buildNumber = 0;
let dirty = true, extensionVisible = true, lastFrameAt = 0, previousFrameAt = 0;
const clock = new THREE.Clock();
const material = (colour) => new THREE.MeshStandardMaterial({ color: colour, roughness: 0.82, metalness: 0.03 });
function box(w, h, d, colour) { const mesh = new THREE.Mesh(new THREE.BoxGeometry(w, h, d), material(colour)); mesh.position.y = h / 2; return mesh; }
function label(text, colour = '#ffffff', background = 'rgba(14,20,28,.82)', scale = 1) {
  const c = document.createElement('canvas'); c.width = 512; c.height = 96; const x = c.getContext('2d');
  x.fillStyle = background; x.fillRect(0, 0, c.width, c.height); x.fillStyle = colour; x.font = '600 38px sans-serif'; x.textAlign = 'center'; x.textBaseline = 'middle'; x.fillText(String(text), 256, 50, 490);
  const texture = new THREE.CanvasTexture(c); texture.colorSpace = THREE.SRGBColorSpace;
  texture.userData.officeOwned = true;
  const sprite = new THREE.Sprite(new THREE.SpriteMaterial({ map: texture, transparent: true, depthTest: false })); sprite.scale.set(3.2 * scale, 0.6 * scale, 1); return sprite;
}
function tint(root, colour) {
  root.traverse((node) => { if (node.isMesh && node.material) { for (const item of Array.isArray(node.material) ? node.material : [node.material]) item.color.multiply(new THREE.Color(colour)); node.castShadow = false; node.receiveShadow = false; } });
}
function ownedClone(source) {
  const object = cloneSkeleton(source);
  object.traverse((node) => {
    if (!node.isMesh) return;
    if (node.geometry) node.geometry = node.geometry.clone();
    if (node.material) node.material = Array.isArray(node.material) ? node.material.map((item) => item.clone()) : node.material.clone();
  });
  return object;
}
async function furniture(key, fallback) {
  const gltf = await loadModel(key); if (!gltf) return fallback();
  const object = ownedClone(gltf.scene); object.scale.setScalar(0.8); return object;
}
async function addPerson(state, group, data, x, z) {
  const gltf = await loadModel('character'); let object;
  if (gltf) { object = ownedClone(gltf.scene); object.scale.setScalar(0.42); tint(object, data.colour); const clipName = manifest.models.character.clips && manifest.models.character.clips[data.pose]; const clip = THREE.AnimationClip.findByName(gltf.animations, clipName || ''); if (clip) { const mixer = new THREE.AnimationMixer(object); mixer.clipAction(clip).play(); state.mixers.push(mixer); } }
  else { object = new THREE.Group(); const body = new THREE.Mesh(new THREE.CapsuleGeometry(0.28, 0.65, 4, 8), material(data.colour)); body.position.y = 0.8; object.add(body); const head = new THREE.Mesh(new THREE.SphereGeometry(0.23, 10, 8), material(0xe7c6a5)); head.position.y = 1.55; object.add(head); if (data.pose === 'raiseHand') { const arm = box(0.12, 0.85, 0.12, data.colour); arm.position.set(0.42, 1.55, 0); arm.rotation.z = -0.16; object.add(arm); } }
  object.position.set(x, 0, z); object.userData.person = data; object.traverse((node) => { node.userData.personRoot = object; state.pickables.push(node); });
  const tag = label(data.tag, data.colour, 'rgba(9,13,18,.9)', 0.72); tag.position.set(0, 2.25, 0); object.add(tag); group.add(object);
}
async function addDesk(group, x, z, failed) {
  const desk = await furniture('desk', () => box(2.25, 0.72, 0.82, 0x835b38)); desk.position.set(x, desk.position.y || 0, z); group.add(desk);
  const chair = await furniture('chair', () => { const g = new THREE.Group(); const seat = box(0.62, 0.48, 0.62, 0x34495e); const back = box(0.62, 0.82, 0.12, 0x34495e); back.position.set(0, 0.83, 0.3); g.add(seat, back); return g; }); chair.position.set(x, 0, z + 1); group.add(chair);
  const computer = await furniture('computer', () => { const g = new THREE.Group(); const screen = box(0.72, 0.48, 0.08, failed ? 0xff3f47 : 0x55b8ff); screen.position.set(0, 0.88, 0); g.add(screen); return g; }); computer.position.set(x, 0, z); group.add(computer);
  if (failed) { const lamp = new THREE.PointLight(0xff2028, 3, 4); lamp.position.set(x, 1.3, z); group.add(lamp); }
}
const roleNames = { coding: 'Coding', review: 'Review', qc: 'QC', research: 'Research' };
async function makeRoom(state, room, index) {
  const g = new THREE.Group(); const col = index % 2; const row = Math.floor(index / 2); g.position.set(col * 15, 0, row * 12); state.root.add(g);
  const floor = box(13, 0.16, 10, index % 2 ? 0x334957 : 0x354451); floor.position.y = -0.08; g.add(floor);
  const back = box(13, 2.2, 0.14, 0x526170); back.position.set(0, 1.1, -5); g.add(back); const side = box(0.14, 2.2, 10, 0x526170); side.position.set(-6.5, 1.1, 0); g.add(side);
  const title = label(room.id, '#dcecff', 'rgba(22,32,43,.95)', 1.15); title.position.set(0, 2.8, -4.72); g.add(title);
  const plant = await furniture('plant', () => { const p = new THREE.Group(); const pot = box(0.65, 0.55, 0.65, 0x9b583d); const leaves = new THREE.Mesh(new THREE.ConeGeometry(0.65, 1.5, 7), material(0x4f9a5c)); leaves.position.y = 1.25; p.add(pot, leaves); return p; }); plant.position.set(5.4, 0, -3.8); g.add(plant);
  await addDesk(g, 0, -3.5, false); for (let i = 0; i < room.pm.length; i++) await addPerson(state, g, room.pm[i], -0.7 + i * 1.4, -2.6);
  const positions = { coding: [-3.7, -0.8], review: [3.7, -0.8], qc: [-3.7, 2.8], research: [3.7, 2.8] };
  for (const role of Object.keys(positions)) {
    const cluster = room.clusters[role], p = positions[role]; const heading = label(roleNames[role] + (cluster.overflow ? ' +' + cluster.overflow : ''), cluster.failed ? '#ff6469' : '#d8e5ef', 'rgba(18,25,33,.84)', 0.7); heading.position.set(p[0], 2.15, p[1] - 1.15); g.add(heading);
    await addDesk(g, p[0], p[1], cluster.failed);
    const seats = [[-0.75, 0.8], [0.75, 0.8], [-0.75, 1.75], [0.75, 1.75]];
    for (let i = 0; i < cluster.people.length; i++) await addPerson(state, g, cluster.people[i], p[0] + seats[i][0], p[1] + seats[i][1]);
  }
}
function boardTexture(lobby) {
  const c = document.createElement('canvas'); c.width = 640; c.height = 420; const x = c.getContext('2d'); x.fillStyle = '#13202a'; x.fillRect(0, 0, 640, 420); x.strokeStyle = '#67c7b5'; x.lineWidth = 10; x.strokeRect(5, 5, 630, 410); x.fillStyle = '#dff8f2'; x.font = 'bold 45px sans-serif'; x.fillText('LOBBY · LIVE', 35, 65); x.font = '32px monospace'; let y = 125; for (const row of lobby.board) { x.fillText(row.agent.padEnd(12) + String(row.running).padStart(2) + '  ↑' + row.asking, 35, y); y += 48; } x.fillStyle = lobby.user.waiting ? '#ffd866' : '#9eb5c3'; x.fillText('USER WAITING: ' + lobby.user.count, 35, 370); const t = new THREE.CanvasTexture(c); t.colorSpace = THREE.SRGBColorSpace; t.userData.officeOwned = true; return t;
}
async function makeLobby(state, lobby, roomCount, overflow) {
  const g = new THREE.Group(); g.position.set(roomCount > 1 ? 7.5 : 0, 0, -8); state.root.add(g); const frame = await furniture('board', () => box(7, 4.8, 0.25, 0x795a38)); frame.position.y = 0; g.add(frame); const board = new THREE.Mesh(new THREE.PlaneGeometry(6.4, 4.2), new THREE.MeshBasicMaterial({ map: boardTexture(lobby) })); board.position.set(0, 2.45, 0.14); g.add(board);
  if (overflow) { const tag = label('+' + overflow + ' rooms', '#ffd866'); tag.position.set(0, 4.8, 0); g.add(tag); }
}
function disposeState(state) {
  for (const mixer of state.mixers) { mixer.stopAllAction(); mixer.uncacheRoot(mixer.getRoot()); }
  const geometries = new Set(), materials = new Set(), textures = new Set();
  state.root.traverse((node) => {
    if (node.geometry) geometries.add(node.geometry);
    const list = node.material ? (Array.isArray(node.material) ? node.material : [node.material]) : [];
    for (const item of list) {
      materials.add(item);
      for (const value of Object.values(item)) if (value && value.isTexture && value.userData && value.userData.officeOwned) textures.add(value);
    }
  });
  for (const texture of textures) texture.dispose();
  for (const item of materials) item.dispose();
  for (const geometry of geometries) geometry.dispose();
  state.root.clear(); state.mixers.length = 0; state.pickables.length = 0;
}
async function rebuild(model) {
  if (!model || model.key === currentKey) return; const ticket = ++buildNumber; lastModel = model;
  const candidate = { root: new THREE.Group(), mixers: [], pickables: [] };
  for (let i = 0; i < model.rooms.length; i++) { await makeRoom(candidate, model.rooms[i], i); if (ticket !== buildNumber) { disposeState(candidate); return; } }
  await makeLobby(candidate, model.lobby, model.rooms.length, model.overflowRooms);
  if (ticket !== buildNumber) { disposeState(candidate); return; }
  const previous = activeState; world.remove(previous.root); world.add(candidate.root); activeState = candidate;
  currentKey = model.key; dirty = true; disposeState(previous);
}

function resize() { const w = Math.max(1, canvas.clientWidth), h = Math.max(1, canvas.clientHeight); if (canvas.width !== Math.floor(w * renderer.getPixelRatio()) || canvas.height !== Math.floor(h * renderer.getPixelRatio())) { renderer.setSize(w, h, false); camera.aspect = w / h; camera.updateProjectionMatrix(); dirty = true; } }
window.addEventListener('resize', resize);
window.addEventListener('message', (event) => { const message = event.data || {}; if (message.type === 'office') rebuild(message.scene); if (message.type === 'visible') { extensionVisible = !!message.value; dirty = true; } });
document.addEventListener('visibilitychange', () => { dirty = true; });
controls.addEventListener('change', () => { dirty = true; });
let pointerDown = null;
canvas.addEventListener('pointerdown', (event) => { if (event.button === 0) pointerDown = { x: event.clientX, y: event.clientY }; });
canvas.addEventListener('click', (event) => { const start = pointerDown; pointerDown = null; if (start && Math.hypot(event.clientX - start.x, event.clientY - start.y) > 4) return; const rect = canvas.getBoundingClientRect(); const mouse = new THREE.Vector2((event.clientX - rect.left) / rect.width * 2 - 1, -(event.clientY - rect.top) / rect.height * 2 + 1); const ray = new THREE.Raycaster(); ray.setFromCamera(mouse, camera); const hit = ray.intersectObjects(activeState.pickables, true)[0]; if (!hit) return; let root = hit.object; while (root && !root.userData.person) root = root.parent; const data = root && root.userData.person; if (data && data.kind === 'run') window.officeApi.postMessage({ type: 'run', id: data.id }); });
function animate(now) { requestAnimationFrame(animate); const visible = extensionVisible && document.visibilityState !== 'hidden' && canvas.style.display !== 'none'; const animating = activeState.mixers.length > 0; if (scenePolicy.framePolicy({ visible, animating, lastFrameAt, now, dirty }) === 'skip') return; resize(); const delta = previousFrameAt ? Math.min(0.1, (now - previousFrameAt) / 1000) : clock.getDelta(); previousFrameAt = now; for (const mixer of activeState.mixers) mixer.update(delta); controls.update(); renderer.render(world, camera); lastFrameAt = now; dirty = false; }
requestAnimationFrame(animate);
if (window.officeScene) rebuild(window.officeScene);
window.office3dRefresh = () => { extensionVisible = true; dirty = true; };
window.office3dReady = true;
