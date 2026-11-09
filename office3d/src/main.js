import * as THREE from 'three';
import { GLTFLoader } from 'three/addons/loaders/GLTFLoader.js';
import { OrbitControls } from 'three/addons/controls/OrbitControls.js';
import { clone as cloneSkeleton } from 'three/addons/utils/SkeletonUtils.js';
import scenePolicy from '../../extension/scene.js';

const canvas = document.getElementById('office3d');
window.office3dReady = false; // scene built (preview/screenshots wait on this)
const renderer = new THREE.WebGLRenderer({ canvas, antialias: false, alpha: false });
renderer.setPixelRatio(Math.min(devicePixelRatio || 1, 1.5));
renderer.setClearColor(0x18202b);
renderer.outputColorSpace = THREE.SRGBColorSpace;
const world = new THREE.Scene();
world.fog = new THREE.Fog(0x18202b, 48, 88);
world.add(new THREE.HemisphereLight(0xe6f2ff, 0x293523, 2.2));
const sun = new THREE.DirectionalLight(0xffffff, 1.8); sun.position.set(10, 18, 8); world.add(sun);
const camera = new THREE.PerspectiveCamera(48, 1, 1, 90); camera.position.set(18, 15, -20);
const controls = new OrbitControls(camera, canvas); controls.enableDamping = false; controls.maxPolarAngle = Math.PI * 0.48; controls.minDistance = 7; controls.maxDistance = 65; controls.target.set(5, 0, 1);

const bundleSrc = document.currentScript && document.currentScript.src || location.href;
const assetBase = new URL('assets/', bundleSrc);
const loader = new GLTFLoader();
let manifest = { models: {} };
let assets = scenePolicy.assetPlan(manifest), placements = scenePolicy.assetPlacement(manifest), manifestLoaded = false;
const modelCache = new Map();
const cachedGltfs = [];
fetch(new URL('manifest.json', assetBase)).then((r) => r.ok ? r.json() : Promise.reject(new Error('manifest'))).then((x) => {
  manifest = x; assets = scenePolicy.assetPlan(manifest); placements = scenePolicy.assetPlacement(manifest); manifestLoaded = true; modelCache.clear(); dirty = true;
  if (lastModel) { currentKey = ''; requestRebuild(lastModel); }
}).catch((error) => { console.error('office3d manifest load failed', error); manifestLoaded = true; if (lastModel) requestRebuild(lastModel); });
function loadModel(key) {
  if (modelCache.has(key)) return modelCache.get(key);
  if (!manifestLoaded || !assets[key]) return Promise.resolve(null);
  const request = new Promise((resolve) => loader.load(new URL(assets[key], assetBase).href, (gltf) => { cachedGltfs.push(gltf); resolve(gltf); }, undefined, () => resolve(null)));
  modelCache.set(key, request); return request;
}

let activeState = { root: new THREE.Group(), mixers: [], typing: [], attachments: [], pickables: [], hovered: null, failureLightCount: 0 }; world.add(activeState.root);
let currentKey = '', currentRoomSet = '', currentRoomCount = 0, currentGridWidth = 0, currentGridDepth = 0, lastModel = null, buildNumber = 0;
let dirty = true, hasBuilt = false, hasFramed = false, extensionVisible = true, lastFrameAt = 0, previousFrameAt = 0;
const material = (colour) => new THREE.MeshStandardMaterial({ color: colour, roughness: 0.82, metalness: 0.03 });
function box(w, h, d, colour) { const mesh = new THREE.Mesh(new THREE.BoxGeometry(w, h, d), material(colour)); mesh.position.y = h / 2; return mesh; }
function label(text, colour = '#ffffff', background = 'rgba(14,20,28,.82)', scale = 1) {
  const lines = String(text).split('\n'); const c = document.createElement('canvas'); c.width = 512; c.height = lines.length > 1 ? 144 : 96; const x = c.getContext('2d');
  x.fillStyle = background; x.fillRect(0, 0, c.width, c.height); x.fillStyle = colour; x.font = lines.length > 1 ? '600 32px sans-serif' : '600 38px sans-serif'; x.textAlign = 'center'; x.textBaseline = 'middle'; lines.forEach((line, index) => x.fillText(line, 256, lines.length > 1 ? 42 + index * 50 : 50, 490));
  const texture = new THREE.CanvasTexture(c); texture.colorSpace = THREE.SRGBColorSpace;
  texture.userData.officeOwned = true;
  const sprite = new THREE.Sprite(new THREE.SpriteMaterial({ map: texture, transparent: true, depthTest: false })); sprite.scale.set(3.6 * scale, (lines.length > 1 ? 1 : 0.68) * scale, 1); sprite.renderOrder = 1; return sprite;
}
function roleLabel(text, colour) { const sprite = label(text, colour, 'rgba(18,25,33,.9)', 0.62); sprite.renderOrder = 0; return sprite; }
function wallLabel(text, colour) {
  const c = document.createElement('canvas'); c.width = 512; c.height = 96; const x = c.getContext('2d');
  x.fillStyle = 'rgba(22,32,43,.95)'; x.fillRect(0, 0, 512, 96); x.fillStyle = colour; x.font = '700 38px sans-serif'; x.textAlign = 'center'; x.textBaseline = 'middle'; x.fillText(text, 256, 50, 490);
  const texture = new THREE.CanvasTexture(c); texture.colorSpace = THREE.SRGBColorSpace; texture.userData.officeOwned = true;
  return new THREE.Mesh(new THREE.PlaneGeometry(3.8, 0.7), new THREE.MeshBasicMaterial({ map: texture, transparent: true, side: THREE.FrontSide, polygonOffset: true, polygonOffsetFactor: -1 }));
}
function tint(root, colour) {
  const lifted = new THREE.Color(colour).lerp(new THREE.Color(0xffffff), 0.35);
  root.traverse((node) => { if (node.isMesh && node.material) { for (const item of Array.isArray(node.material) ? node.material : [node.material]) item.color.lerp(lifted, 0.65); node.castShadow = false; node.receiveShadow = false; } });
}
function ownedClone(source) {
  const object = cloneSkeleton(source);
  object.traverse((node) => {
    if (!node.isMesh) return;
    if (node.geometry) node.geometry = node.geometry.clone();
    if (node.material) node.material = Array.isArray(node.material) ? node.material.map((item) => ownedMaterial(item)) : ownedMaterial(node.material);
  });
  return object;
}
function ownedMaterial(source) {
  const item = source.clone(); item.userData = Object.assign({}, item.userData, { officeOwned: true });
  for (const value of Object.values(item)) if (value && value.isTexture) value.userData = Object.assign({}, value.userData, { officeOwned: true });
  return item;
}
async function furniture(key, fallback) {
  const gltf = await loadModel(key); if (!gltf) return fallback();
  const object = ownedClone(gltf.scene); const placement = placements[key] || { scale: 0.8, offset: [0, 0, 0], rotationY: 0 };
  const meshOffsets = manifest.models[key] && manifest.models[key].meshOffsets || {};
  object.traverse((node) => { const move = meshOffsets[node.name]; if (Array.isArray(move) && move.length === 3) node.position.add(new THREE.Vector3(move[0], move[1], move[2])); });
  // Kenney-style models have their origin at a corner: centre x/z and put the base on the floor before placing.
  object.scale.setScalar(placement.scale); const bounds = new THREE.Box3().setFromObject(object), centre = bounds.getCenter(new THREE.Vector3());
  object.position.set(-centre.x, -bounds.min.y, -centre.z); const placed = new THREE.Group(); placed.add(object);
  placed.position.set(placement.offset[0], placement.offset[1], placement.offset[2]); placed.rotation.y = placement.rotationY; return placed;
}
function findNode(root, names) { let found = null; for (const name of names) { root.traverse((node) => { if (!found && node.name === name) found = node; }); if (found) break; } return found; }
const ATTACH_POINT = new THREE.Vector3(), CAMERA_RIGHT = new THREE.Vector3();
function updateAttachment(item) {
  // Runs for every attachment every frame, so the scratch vectors are module-level.
  ATTACH_POINT.copy(item.node.getWorldPosition(ATTACH_POINT)); ATTACH_POINT.y += item.offset;
  // A badge sits beside whatever tag sprite is currently shown, on the camera's right axis, so it never
  // overlaps the tag text nor the bubble stacked above the head.
  const beside = item.beside && item.beside();
  if (beside) {
    if (beside !== item.lastBeside) { item.lastBeside = beside; item.besideOffset = beside.scale.x / 2 + item.sprite.scale.x / 2 + 0.05; }
    ATTACH_POINT.addScaledVector(CAMERA_RIGHT.set(1, 0, 0).applyQuaternion(camera.quaternion), item.besideOffset);
  }
  const cameraSide = typeof item.cameraSide === 'function' ? item.cameraSide() : item.cameraSide;
  if (cameraSide) ATTACH_POINT.addScaledVector(CAMERA_RIGHT.set(1, 0, 0).applyQuaternion(camera.quaternion), cameraSide);
  item.sprite.position.copy(item.parent.worldToLocal(ATTACH_POINT));
}
const TYPING_BONES = scenePolicy.CHARACTER_BONES;
const ROTATION_AXIS_X = new THREE.Vector3(1, 0, 0), ROTATION_AXIS_Y = new THREE.Vector3(0, 1, 0), TYPING_QUAT = new THREE.Quaternion();
const ACTION_GLYPHS = { run: '▶', edit: '✎', read: '●', ask: '?' };
// Action icons are square round badges with a redrawable canvas, so a new command rewrites the existing
// texture instead of adding a node (a rebuild would replay every async furniture load for a one-character
// change). The badge is drawn on its own 128x128 canvas so the glyph fills the disc instead of floating in
// a wide bar, and it is placed beside the tag rather than over it.
function actionSprite(kind) {
  const c = document.createElement('canvas'); c.width = 128; c.height = 128;
  const texture = new THREE.CanvasTexture(c); texture.colorSpace = THREE.SRGBColorSpace; texture.userData.officeOwned = true;
  const sprite = new THREE.Sprite(new THREE.SpriteMaterial({ map: texture, transparent: true, depthTest: false }));
  sprite.scale.set(0.45, 0.45, 1); sprite.renderOrder = 2;
  sprite.userData.officeOwned = true;
  sprite.userData.drawn = null;
  sprite.userData.draw = (nextKind) => {
    const glyph = ACTION_GLYPHS[nextKind];
    // A quiet poll repeats the same kind: skip the canvas work and the texture re-upload.
    if (nextKind === sprite.userData.drawn) { sprite.visible = !!glyph; return; }
    sprite.userData.drawn = nextKind; sprite.visible = !!glyph; if (!glyph) return;
    const x = c.getContext('2d'); x.clearRect(0, 0, c.width, c.height);
    x.fillStyle = 'rgba(55,148,255,.95)'; x.beginPath(); x.arc(64, 64, 60, 0, Math.PI * 2); x.fill();
    x.fillStyle = '#ffffff'; x.font = '700 76px sans-serif'; x.textAlign = 'center'; x.textBaseline = 'middle'; x.fillText(glyph, 64, 68, 100);
    texture.needsUpdate = true;
  };
  sprite.userData.draw(kind);
  return sprite;
}
function finishedSprite() {
  const c = document.createElement('canvas'); c.width = 128; c.height = 128; const x = c.getContext('2d');
  x.fillStyle = 'rgba(9,13,18,.92)'; x.beginPath(); x.roundRect(4, 4, 120, 120, 20); x.fill();
  x.strokeStyle = '#56d364'; x.lineWidth = 8; x.stroke(); x.fillStyle = '#56d364'; x.font = '700 88px sans-serif'; x.textAlign = 'center'; x.textBaseline = 'middle'; x.fillText('✓', 64, 68);
  const texture = new THREE.CanvasTexture(c); texture.colorSpace = THREE.SRGBColorSpace; texture.userData.officeOwned = true;
  const sprite = new THREE.Sprite(new THREE.SpriteMaterial({ map: texture, transparent: true, depthTest: false })); sprite.scale.set(0.42, 0.42, 1); sprite.renderOrder = 3; return sprite;
}
function bubbleSprite(text) {
  const measure = document.createElement('canvas').getContext('2d'); measure.font = '600 38px sans-serif'; const draft = scenePolicy.bubbleSizing(text), sizing = scenePolicy.bubbleSizing(text, draft.lines.map((line) => measure.measureText(line).width));
  const c = document.createElement('canvas'); c.width = sizing.canvasWidth; c.height = sizing.canvasHeight; const x = c.getContext('2d');
  x.fillStyle = 'rgba(255,216,102,.96)'; x.fillRect(0, 0, c.width, c.height); x.fillStyle = '#3a2b00'; x.font = '600 38px sans-serif'; x.textAlign = 'center'; x.textBaseline = 'middle';
  sizing.lines.forEach((line, index) => x.fillText(line, c.width / 2, c.height * (index + 1) / (sizing.lines.length + 1), c.width - 24));
  const texture = new THREE.CanvasTexture(c); texture.colorSpace = THREE.SRGBColorSpace; texture.userData.officeOwned = true;
  const sprite = new THREE.Sprite(new THREE.SpriteMaterial({ map: texture, transparent: true, depthTest: false })); sprite.scale.set(sizing.width, sizing.height, 1); sprite.renderOrder = 3; return sprite;
}
// Tag sprites get the same redrawable-canvas treatment as the action badge: the second line carries the
// live `Nm / Cm` clock, so every poll rewrites the texture in place instead of rebuilding the scene.
function tagSprite(rows, scale) {
  const c = document.createElement('canvas'); c.width = 512; c.height = rows > 1 ? 144 : 96;
  const texture = new THREE.CanvasTexture(c); texture.colorSpace = THREE.SRGBColorSpace; texture.userData.officeOwned = true;
  const sprite = new THREE.Sprite(new THREE.SpriteMaterial({ map: texture, transparent: true, depthTest: false }));
  sprite.userData.officeOwned = true;
  sprite.scale.set(3.6 * scale, (rows > 1 ? 1 : 0.68) * scale, 1); sprite.renderOrder = 1;
  sprite.userData.drawn = null;
  // Returns false when the drawn string and colour are unchanged, so a quiet poll never re-uploads a texture.
  sprite.userData.draw = (text, colour) => {
    const lines = String(text == null ? '' : text).split('\n');
    const signature = (colour || '') + '\n' + lines.join('\n');
    if (signature === sprite.userData.drawn) return false;
    sprite.userData.drawn = signature;
    const x = c.getContext('2d'); x.clearRect(0, 0, c.width, c.height);
    x.fillStyle = rows > 1 ? 'rgba(9,13,18,.9)' : 'rgba(9,13,18,.88)'; x.fillRect(0, 0, c.width, c.height);
    x.fillStyle = colour || '#ffffff'; x.font = rows > 1 ? '600 32px sans-serif' : '600 38px sans-serif';
    x.textAlign = 'center'; x.textBaseline = 'middle';
    lines.forEach((line, index) => x.fillText(line, 256, rows > 1 ? 42 + index * 50 : 50, 490));
    texture.needsUpdate = true;
    return true;
  };
  return sprite;
}
function personRoots() {
  return activeState.pickables.map((node) => node.userData.personRoot)
    .filter((root, position, all) => root && all.indexOf(root) === position);
}
// The badge rides beside whichever tag is visible (compact, or full while hovering/asking/failed).
function visibleTag(object) {
  const full = object.userData.tagFull, compact = object.userData.tagCompact;
  if (full && full.visible) return full;
  return compact && compact.visible ? compact : null;
}
// Apply one entry of scene.actionPatch's plan to a drawn person: glyph, tooltip and the live tag line/colour.
function applyPatch(root, entry) {
  root.userData.person = entry.person;
  if (root.userData.actionIcon) root.userData.actionIcon.userData.draw(entry.kind);
  if (root.userData.tagCompact) root.userData.tagCompact.userData.draw(entry.person.tag, entry.tagColour);
  if (root.userData.tagFull) root.userData.tagFull.userData.draw(entry.person.tag + '\n' + entry.tagText, entry.tagColour);
  root.userData.tooltip = entry.tooltip;
  // The native title is normally refreshed on pointermove; when the hovered person's action ends while the
  // cursor is still, the stale tooltip would otherwise stay until the mouse moves again.
  if (activeState.hovered === root) canvas.title = entry.tooltip;
}
// Same key (rooms, people, seats, states): the poll only moved the action/clock forward, so patch the
// sprites from the pure plan scene.actionPatch computes instead of rebuilding the scene.
function refreshActions(model) {
  const roots = new Map();
  for (const root of personRoots()) {
    const person = root.userData.person;
    if (person && person.id != null && !roots.has(String(person.id))) roots.set(String(person.id), root);
  }
  const drawn = Array.from(roots.values()).map((root) => root.userData.person);
  for (const entry of scenePolicy.actionPatch(model, drawn)) {
    const root = roots.get(String(entry.id));
    if (root) applyPatch(root, entry);
  }
  dirty = true;
}
function addIcon(state, group, object, data, head, topOffset) {
  const icon = actionSprite(data.action && data.action.kind); group.add(icon);
  // The badge shares the tag's height and sits to its right (see updateAttachment), so it never covers the
  // tag text, the bubble or the green check stacked above the head.
  state.attachments.push({ sprite: icon, node: head, parent: group, offset: 0.3, beside: () => visibleTag(object) });
  updateAttachment(state.attachments[state.attachments.length - 1]);
  object.userData.actionIcon = icon;
  return topOffset;
}
function makeBlobTexture() {
  const c = document.createElement('canvas'); c.width = 128; c.height = 128; const x = c.getContext('2d');
  const gradient = x.createRadialGradient(64, 64, 4, 64, 64, 62); gradient.addColorStop(0, 'rgba(0,0,0,.42)'); gradient.addColorStop(0.65, 'rgba(0,0,0,.18)'); gradient.addColorStop(1, 'rgba(0,0,0,0)'); x.fillStyle = gradient; x.fillRect(0, 0, 128, 128);
  const texture = new THREE.CanvasTexture(c); texture.colorSpace = THREE.SRGBColorSpace; return texture;
}
const blobTexture = makeBlobTexture();
function addBlobShadow(group, x, z, width, depth) {
  const shadow = new THREE.Mesh(new THREE.PlaneGeometry(width, depth), new THREE.MeshBasicMaterial({ map: blobTexture, transparent: true, depthWrite: false, opacity: 0.72 }));
  shadow.rotation.x = -Math.PI / 2; shadow.position.set(x, 0.005, z); shadow.renderOrder = 0; group.add(shadow); return shadow;
}
async function addPerson(state, group, data, x, z, station) {
  const gltf = await loadModel('character'); let object; let mixer = null;
  if (gltf) {
    object = ownedClone(gltf.scene); object.scale.setScalar(0.42); tint(object, data.colour);
    const character = manifest.models.character || {}, clips = character.clips || {};
    const seatedPlan = scenePolicy.workClipState(1, character); const clipName = station ? seatedPlan.clip : clips[data.pose];
    const clip = THREE.AnimationClip.findByName(gltf.animations, clipName || '');
    if (clip) {
      mixer = new THREE.AnimationMixer(object); mixer.officeAnimating = !station; const action = mixer.clipAction(clip); action.play();
      if (station) { const plan = scenePolicy.workClipState(clip.duration, character); action.time = plan.time; action.paused = true; action.setEffectiveTimeScale(plan.timeScale); }
      mixer.update(0); state.mixers.push(mixer);
      if (station && data.pose === 'raiseHand') {
        const wave = THREE.AnimationClip.findByName(gltf.animations, clips.raiseHand || '');
        if (wave) {
          const armTracks = wave.tracks.filter((track) => scenePolicy.raiseHandTrack(track.name));
          const armClip = new THREE.AnimationClip('RaisedHand.R', wave.duration, armTracks); const raised = mixer.clipAction(armClip);
          raised.play(); raised.time = wave.duration * Math.max(0, Math.min(1, Number(character.raiseHandTime) || 0.35)); raised.paused = true; raised.setEffectiveTimeScale(0); mixer.update(0);
        }
      }
    }
    // Frozen seated body + small quaternion deltas: left/right arms alternate without fighting the mixer.
    if (data.pose === 'work' && data.state === 'working') {
      scenePolicy.applyTypingReach(THREE, object, character.typing);
      const bones = [];
      for (const name of TYPING_BONES) { const node = findNode(object, [name]); if (node) bones.push({ node, base: node.quaternion.clone(), lower: name.indexOf('LowerArm') === 0, side: /R$/.test(name) ? 'right' : 'left' }); }
      const head = findNode(object, ['Head']);
      if (bones.length) state.typing.push({ bones, head: head && { node: head, base: head.quaternion.clone() }, offset: state.typing.length });
    }
  }
  else { object = new THREE.Group(); const body = new THREE.Mesh(new THREE.CapsuleGeometry(0.28, 0.65, 4, 8), material(data.colour)); body.position.y = 0.8; object.add(body); const head = new THREE.Mesh(new THREE.SphereGeometry(0.23, 10, 8), material(0xe7c6a5)); head.position.y = 1.55; object.add(head); if (data.pose === 'raiseHand') { const arm = box(0.12, 0.85, 0.12, data.colour); arm.position.set(0.42, 1.55, 0); arm.rotation.z = -0.16; object.add(arm); } }
  object.position.set(x, 0, z); object.rotation.y = Math.PI; group.add(object); object.updateWorldMatrix(true, true);
  const seated = station && scenePolicy.personSpot(data, { chair: { x, z } }).seated; const hips = findNode(object, ['Hips']);
  if (seated && hips) {
    const layout = scenePolicy.chairSeatLayout(THREE, station.chair, station.desk); const targetLocal = group.worldToLocal(layout.centre.clone());
    scenePolicy.placeSeatedCharacter({
      face(angle) { object.rotation.y = angle; object.updateWorldMatrix(true, true); },
      hip() { return group.worldToLocal(hips.getWorldPosition(new THREE.Vector3())); },
      move(move) { object.position.x += move.x; object.position.y += move.y; object.position.z += move.z; object.updateWorldMatrix(true, true); }
    }, { centre: targetLocal, facing: layout.facing });
  }
  addBlobShadow(group, object.position.x, object.position.z, 0.9, 0.72);
  object.userData.person = data; object.userData.focus = object.position.clone().add(new THREE.Vector3(0, 1, 0)); object.traverse((node) => { node.userData.personRoot = object; state.pickables.push(node); });
  const head = findNode(object, ['Head_end', 'Head']) || object; const alwaysFull = data.state === 'asking' || data.state === 'failed';
  const compactTag = tagSprite(1, 0.42); const fullTag = tagSprite(2, 0.54);
  compactTag.userData.draw(data.tag, data.tagColour || data.colour);
  fullTag.userData.draw(data.tag + '\n' + scenePolicy.tagLine(data), data.tagColour || data.colour);
  compactTag.visible = !alwaysFull; fullTag.visible = alwaysFull; group.add(compactTag, fullTag); object.userData.tagCompact = compactTag; object.userData.tagFull = fullTag; object.userData.tagAlwaysFull = alwaysFull;
  for (const sprite of [compactTag, fullTag]) { state.attachments.push({ sprite, node: head, parent: group, offset: 0.3 }); updateAttachment(state.attachments[state.attachments.length - 1]); }
  let topOffset = 1.12;
  // Just finished: green check above the head for the ~60 s the person lingers after "done".
  if (data.state === 'finished') { const check = finishedSprite(); group.add(check); state.attachments.push({ sprite: check, node: head, parent: group, offset: topOffset }); updateAttachment(state.attachments[state.attachments.length - 1]); topOffset += 0.5; }
  if (data.bubble) { const bubble = bubbleSprite(data.bubble); group.add(bubble); state.attachments.push({ sprite: bubble, node: head, parent: group, offset: 0.72, cameraSide: () => { const tag = visibleTag(object); return (tag ? tag.scale.x / 2 : 0) + bubble.scale.x / 2 + 0.08; } }); updateAttachment(state.attachments[state.attachments.length - 1]); }
  // Always attach the icon slot: the run may start acting after the scene was built, and the poll patches it.
  topOffset = addIcon(state, group, object, data, head, topOffset);
  // Tooltip shares scene.js's sanitiser with the bubble, so both untrusted sinks strip control characters and
  // newlines before the 60-character cap; the tag prefix is added outside that cap.
  object.userData.tooltip = scenePolicy.actionTooltip(data);
}
async function addChair(group, x, z) {
  const chair = await furniture('chair', () => { const g = new THREE.Group(); const seat = box(0.62, 0.48, 0.62, 0x34495e); const back = box(0.62, 0.82, 0.12, 0x34495e); back.position.set(0, 0.83, 0.3); g.add(seat, back); return g; }); chair.position.set(x + chair.position.x, chair.position.y, z + chair.position.z); group.add(chair); addBlobShadow(group, x, z, 1.05, 0.9); return chair;
}
function screenState(failed, finished) { return failed ? 0xff3f47 : finished ? 0x56d364 : 0x55b8ff; }
// A state panel on the camera-facing side of the monitor: the Kenney computer GLB keeps its own materials,
// so green/red is drawn as a thin overlay that fits whichever monitor we ended up with (GLB or fallback box).
function monitorPanel(computer, failed, finished) {
  const bounds = new THREE.Box3().setFromObject(computer), centre = bounds.getCenter(new THREE.Vector3()), size = bounds.getSize(new THREE.Vector3());
  const local = computer.worldToLocal(centre);
  const panel = new THREE.Mesh(
    new THREE.PlaneGeometry(Math.max(0.34, size.x * 0.7), Math.max(0.22, size.y * 0.45)),
    new THREE.MeshBasicMaterial({ color: screenState(failed, finished), side: THREE.DoubleSide, polygonOffset: true, polygonOffsetFactor: -1 })
  );
  panel.position.set(local.x, local.y, local.z + size.z / 2 + 0.01);
  return panel;
}
async function addDesk(state, group, x, z, chairX, chairZ, failed, finished) {
  const desk = await furniture('desk', () => box(2.25, 0.72, 0.82, 0x835b38)); desk.position.set(x + desk.position.x, desk.position.y, z + desk.position.z); desk.userData.failed = failed; desk.userData.finished = !!finished; desk.userData.focus = new THREE.Vector3(x, 1, z); group.add(desk);
  const chair = await addChair(group, chairX, chairZ);
  const screen = failed || finished;
  const computer = await furniture('computer', () => { const g = new THREE.Group(); const monitor = box(0.72, 0.48, 0.08, screenState(false, false)); monitor.position.set(0, 0.88, 0); g.add(monitor); return g; });
  if (screen) computer.add(monitorPanel(computer, failed, finished));
  computer.position.set(x + computer.position.x, computer.position.y, z + computer.position.z); group.add(computer);
  desk.updateWorldMatrix(true, true); computer.updateWorldMatrix(true, true);
  const deskBounds = scenePolicy.localBounds(THREE, desk, group), monitorBounds = scenePolicy.localBounds(THREE, computer, group);
  const accessories = scenePolicy.deskAccessoryPlacement({
    deskTopHeight: deskBounds.max.y, deskFootprint: deskBounds, monitorFootprint: monitorBounds, seatX: chairX
  });
  const keyboard = await furniture('keyboard', () => box(0.68, 0.06, 0.28, 0x586577));
  keyboard.position.set(accessories.keyboard.x, accessories.keyboard.y, accessories.keyboard.z); group.add(keyboard);
  const mouse = await furniture('mouse', () => { const g = new THREE.Group(); const item = box(0.12, 0.06, 0.2, 0x586577); g.add(item); return g; });
  mouse.position.set(accessories.mouse.x, accessories.mouse.y, accessories.mouse.z); group.add(mouse);
  if (failed && state.failureLightCount < 2) { const lamp = new THREE.PointLight(0xff2028, 3, 4); state.failureLightCount++; lamp.position.set(x, 1.3, z); group.add(lamp); }
  if (finished) { const glow = new THREE.PointLight(0x3fd65f, 1.2, 3); glow.position.set(x, 1.3, z); group.add(glow); }
  return { desk, chair };
}
const roleNames = { coding: 'Coding', review: 'Review', qc: 'QC', research: 'Research' };
async function makeRoom(state, room, index, layout, grid) {
  const g = new THREE.Group(); g.userData.roomId = room.id;
  g.position.set(grid.positions[index].x, 0, grid.positions[index].z); state.root.add(g);
  const floor = box(layout.floor.width, 0.16, layout.floor.depth, index % 2 ? 0x334957 : 0x354451); floor.position.set(layout.floor.centre.x, -0.08, layout.floor.centre.z); floor.userData.frameBoundary = true; g.add(floor);
  const back = box(layout.floor.width, 2.2, 0.14, 0x526170); back.position.set(0, 1.1, layout.floor.minZ); back.userData.frameBoundary = true; g.add(back); const side = box(0.14, 2.2, layout.floor.depth, 0x526170); side.position.set(layout.floor.minX, 1.1, 0); side.userData.frameBoundary = true; g.add(side);
  const title = wallLabel(room.id, '#dcecff'); title.rotation.y = Math.PI; title.position.set(0, 1.78, layout.floor.minZ - 0.071); g.add(title);
  const plant = await furniture('plant', () => { const p = new THREE.Group(); const pot = box(0.65, 0.55, 0.65, 0x9b583d); const leaves = new THREE.Mesh(new THREE.ConeGeometry(0.65, 1.5, 7), material(0x4f9a5c)); leaves.position.y = 1.25; p.add(pot, leaves); return p; }); plant.position.set(layout.floor.maxX - 1, 0, layout.floor.minZ + 1); g.add(plant);
  for (const role of Object.keys(layout.clusters)) { const cluster = room.clusters[role], slot = layout.clusters[role].floorLabel; const heading = roleLabel(roleNames[role] + (cluster.overflow ? ' +' + cluster.overflow : ''), cluster.failed ? '#ff6469' : cluster.finished ? '#56d364' : '#d8e5ef'); heading.position.set(slot.x, 1.6, slot.z); g.add(heading); }
  for (const slot of layout.stations) {
    const person = slot.person, station = await addDesk(state, g, slot.desk.x, slot.desk.z, slot.chair.x, slot.chair.z, !!(person && person.failed), !!(person && person.finished));
    if (person) { const spot = scenePolicy.personSpot(person, slot); await addPerson(state, g, person, spot.x, spot.z, station); }
  }
}
function boardTexture(lobby) {
  const c = document.createElement('canvas'); c.width = 640; c.height = 420; const x = c.getContext('2d'); x.fillStyle = '#13202a'; x.fillRect(0, 0, 640, 420); x.strokeStyle = '#67c7b5'; x.lineWidth = 10; x.strokeRect(5, 5, 630, 410); x.fillStyle = '#dff8f2'; x.font = 'bold 45px sans-serif'; x.fillText('LOBBY · LIVE', 35, 65); x.font = '32px monospace'; let y = 125; for (const row of lobby.board) { x.fillText(row.agent.padEnd(12) + String(row.running).padStart(2) + '  ↑' + row.asking, 35, y); y += 48; } x.fillStyle = lobby.user.waiting ? '#ffd866' : '#9eb5c3'; x.fillText('USER WAITING: ' + lobby.user.count, 35, 370); const t = new THREE.CanvasTexture(c); t.colorSpace = THREE.SRGBColorSpace; t.userData.officeOwned = true; return t;
}
async function makeLobby(state, lobby, floors, overflow) {
  const plan = scenePolicy.lobbyLayout(floors), g = new THREE.Group(); g.userData.lobby = true; state.root.add(g);
  const slab = box(plan.floor.width, 0.16, plan.floor.depth, 0x293b45); slab.position.set(plan.floor.x, -0.08, plan.floor.z); g.add(slab);
  const back = box(plan.floor.width, 3.8, 0.14, 0x526170); back.position.set(plan.floor.x, 1.9, plan.floor.maxZ); g.add(back);
  const frame = await furniture('board', () => box(plan.board.width + 0.2, plan.board.height + 0.2, 0.25, 0x795a38)); frame.position.set(plan.board.x, 0, plan.board.z - 0.08); g.add(frame);
  let frameBounds = scenePolicy.localBounds(THREE, frame, g), frameSize = frameBounds.getSize(new THREE.Vector3()); frame.scale.x *= (plan.board.width + 0.2) / frameSize.x; frame.scale.y *= (plan.board.height + 0.2) / frameSize.y; frameBounds = scenePolicy.localBounds(THREE, frame, g);
  const board = new THREE.Mesh(new THREE.PlaneGeometry(plan.board.width, plan.board.height), new THREE.MeshBasicMaterial({ map: boardTexture(lobby), side: THREE.FrontSide, polygonOffset: true, polygonOffsetFactor: -1 })); board.rotation.y = Math.PI; board.position.set(plan.board.x, plan.board.height / 2 + 0.1, frameBounds.min.z - 0.01); g.add(board);
  if (overflow) { const tag = label('+' + overflow + ' rooms', '#ffd866', 'rgba(14,20,28,.82)', 0.62); tag.position.set(plan.board.x, plan.board.height + 0.5, plan.board.z - 0.25); tag.renderOrder = 1; g.add(tag); }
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
  state.root.clear(); state.mixers.length = 0; state.typing.length = 0; state.attachments.length = 0; state.pickables.length = 0; state.hovered = null;
}
function structuralBounds(root) { const bounds = new THREE.Box3(); root.traverse((node) => { if (node.userData.frameBoundary) bounds.expandByObject(node); }); return bounds.isEmpty() ? new THREE.Box3().setFromObject(root) : bounds; }
function frameContent(root, close) { const bounds = structuralBounds(root); const frame = scenePolicy.cameraFrame({ min: bounds.min, max: bounds.max }, camera.aspect || 1.6, camera.fov, close); const point = new THREE.Vector3(frame.target.x, frame.target.y, frame.target.z); camera.position.set(frame.position.x, frame.position.y, frame.position.z); controls.target.copy(point); controls.maxDistance = Math.max(controls.minDistance, frame.distance * 1.2); camera.lookAt(point); controls.update(); hasFramed = true; dirty = true; }
async function rebuild(model) {
  if (!model) return; if (window.office3dDisposed) return; lastModel = model; if (!manifestLoaded || model.key === currentKey) return; const ticket = ++buildNumber;
  const candidate = { root: new THREE.Group(), mixers: [], typing: [], attachments: [], pickables: [], hovered: null, failureLightCount: 0 };
  const layouts = model.rooms.map((room) => scenePolicy.layoutRoom(room)), grid = scenePolicy.roomGrid(layouts);
  for (let i = 0; i < model.rooms.length; i++) { await makeRoom(candidate, model.rooms[i], i, layouts[i], grid); if (ticket !== buildNumber || window.office3dDisposed) { disposeState(candidate); return; } }
  await makeLobby(candidate, model.lobby, layouts, model.overflowRooms);
  if (ticket !== buildNumber || window.office3dDisposed) { disposeState(candidate); return; }
  const previous = activeState, nextRoomSet = model.rooms.map((room) => room.id).sort().join('\n'); world.remove(previous.root); world.add(candidate.root); activeState = candidate;
  const gridGrew = grid.width > currentGridWidth || grid.depth > currentGridDepth;
  currentKey = model.key; dirty = true; cameraFlight = null; controls.enabled = true; disposeState(previous); if (model.rooms.length && (nextRoomSet !== currentRoomSet || model.rooms.length > currentRoomCount || gridGrew)) frameContent(candidate.root, false); hasBuilt = true; hasFramed = true; currentRoomSet = nextRoomSet; currentRoomCount = model.rooms.length; currentGridWidth = grid.width; currentGridDepth = grid.depth; window.office3dReady = true;
}
function disposeModelCache() {
  // Cached GLB sources are shared by every clone, so they outlive rebuilds; free them on webview unload.
  for (const gltf of cachedGltfs) {
    if (!gltf || !gltf.scene) continue;
    gltf.scene.traverse((node) => {
      if (node.geometry) node.geometry.dispose();
      const list = node.material ? (Array.isArray(node.material) ? node.material : [node.material]) : [];
      for (const item of list) {
        if (!item) continue;
        for (const value of Object.values(item)) if (value && value.isTexture) value.dispose();
        item.dispose();
      }
    });
  }
  cachedGltfs.length = 0; modelCache.clear();
}
// The webview is going away: free the scene, the shared GLB cache and the WebGL context in one place.
// bfcache pages can come back (`event.persisted`), and a second pagehide must not dispose twice; a rebuild
// already in flight checks `office3dDisposed` after its awaits and drops its candidate.
window.addEventListener('pagehide', (event) => {
  if ((event && event.persisted) || window.office3dDisposed) return;
  window.office3dDisposed = true; buildNumber++;
  disposeState(activeState); disposeModelCache(); blobTexture.dispose(); try { renderer.dispose(); renderer.forceContextLoss(); } catch (error) { /* teardown never throws */ }
});
function requestRebuild(model) {
  return rebuild(model).catch((error) => { console.error('office3d rebuild failed', error); });
}

function resize() { const w = Math.max(1, canvas.clientWidth), h = Math.max(1, canvas.clientHeight); if (canvas.width !== Math.floor(w * renderer.getPixelRatio()) || canvas.height !== Math.floor(h * renderer.getPixelRatio())) { renderer.setSize(w, h, false); camera.aspect = w / h; camera.updateProjectionMatrix(); dirty = true; } }
window.addEventListener('resize', resize);
window.addEventListener('message', (event) => {
  const message = event.data || {};
  if (message.type === 'office') {
    // Same key: no structural change, so patch the action icons/tooltips instead of rebuilding the scene.
    const incoming = message.scene;
    if (incoming && incoming.key && incoming.key === currentKey) { refreshActions(incoming); return; }
    requestRebuild(incoming);
  }
  if (message.type === 'visible') { extensionVisible = !!message.value; dirty = true; }
});
document.addEventListener('visibilitychange', () => { dirty = true; });
let windowFocused = document.hasFocus() || document.visibilityState === 'visible';
let animationTime = performance.now();
function resumeAnimation() { if (!windowFocused) previousFrameAt = 0; windowFocused = true; dirty = true; }
window.addEventListener('blur', () => { windowFocused = false; previousFrameAt = 0; dirty = true; });
window.addEventListener('focus', resumeAnimation);
document.addEventListener('pointerdown', resumeAnimation);
document.addEventListener('keydown', resumeAnimation);
controls.addEventListener('change', () => { dirty = true; });
controls.addEventListener('start', () => { cameraFlight = null; controls.enabled = true; dirty = true; });
let pointerDown = null, cameraFlight = null;
function showHoveredTag(root, hovered) { if (!root || !root.userData.tagFull) return; const full = root.userData.tagAlwaysFull || hovered; root.userData.tagFull.visible = full; root.userData.tagCompact.visible = !full; }
function setHoveredPerson(root) { if (activeState.hovered === root) return; showHoveredTag(activeState.hovered, false); activeState.hovered = root || null; showHoveredTag(activeState.hovered, true); dirty = true; }
canvas.addEventListener('pointerdown', (event) => { if (event.button === 0) pointerDown = { x: event.clientX, y: event.clientY }; });
canvas.addEventListener('pointercancel', () => { pointerDown = null; });
canvas.addEventListener('pointerleave', () => { pointerDown = null; setHoveredPerson(null); canvas.title = ''; });
canvas.addEventListener('click', (event) => { const start = pointerDown; pointerDown = null; if (start && Math.hypot(event.clientX - start.x, event.clientY - start.y) > 4) return; const rect = canvas.getBoundingClientRect(); const mouse = new THREE.Vector2((event.clientX - rect.left) / rect.width * 2 - 1, -(event.clientY - rect.top) / rect.height * 2 + 1); const ray = new THREE.Raycaster(); ray.setFromCamera(mouse, camera); const hit = ray.intersectObjects(activeState.pickables, true)[0]; if (!hit) return; let root = hit.object; while (root && !root.userData.person) root = root.parent; const data = root && root.userData.person; if (data && data.kind === 'run') window.officeApi.postMessage({ type: 'run', id: data.id, state: data.state }); });
canvas.addEventListener('pointermove', (event) => { const rect = canvas.getBoundingClientRect(); const mouse = new THREE.Vector2((event.clientX - rect.left) / rect.width * 2 - 1, -(event.clientY - rect.top) / rect.height * 2 + 1); const ray = new THREE.Raycaster(); ray.setFromCamera(mouse, camera); const hit = ray.intersectObjects(activeState.pickables, true)[0]; let root = hit && hit.object; while (root && !root.userData.person) root = root.parent; setHoveredPerson(root); canvas.title = root && root.userData.tooltip ? root.userData.tooltip : ''; });
window.office3dFocus = (kind, index) => { const roots = activeState.pickables.map((node) => node.userData.personRoot).filter((root, position, all) => root && all.indexOf(root) === position); let targets = roots.filter((root) => root.userData.person && root.userData.person.state === kind); if (!targets.length && kind === 'failed') { activeState.root.traverse((node) => { if (node.userData.failed) targets.push(node); }); } if (!targets.length) return false; const target = targets[Math.abs(Number(index) || 0) % targets.length]; const localPoint = (target.userData.focus || target.position).clone(); const point = target.parent ? target.parent.localToWorld(localPoint) : localPoint; const offset = new THREE.Vector3(6, 6, -8); const distance = Math.max(controls.minDistance, Math.min(controls.maxDistance, offset.length())); offset.setLength(distance); controls.enabled = false; cameraFlight = { started: animationTime, from: camera.position.clone(), to: point.clone().add(offset), oldTarget: controls.target.clone(), target: point }; dirty = true; return true; };
window.office3dFrameRoom = (id) => { let room = null; activeState.root.children.forEach((item) => { if (item.userData.roomId === id) room = item; }); if (!room) return false; frameContent(room, true); return true; };
function animate(now) { if (window.office3dDisposed) return; requestAnimationFrame(animate); if (scenePolicy.framePolicy({ get visible() { return scenePolicy.renderGate({ built: hasBuilt, framed: hasFramed }) && extensionVisible && document.visibilityState !== 'hidden' && canvas.style.display !== 'none'; }, focused: windowFocused, get animating() { return activeState.typing.length > 0 || !!cameraFlight || activeState.mixers.some(scenePolicy.mixerIsAnimating); }, lastFrameAt, now, dirty }) === 'skip') return; resize(); const delta = windowFocused && previousFrameAt ? Math.min(0.1, (now - previousFrameAt) / 1000) : 0; previousFrameAt = windowFocused ? now : 0; animationTime += delta * 1000; for (const mixer of activeState.mixers) if (scenePolicy.mixerIsAnimating(mixer)) mixer.update(delta); for (const typing of activeState.typing) { const character = manifest.models.character || {}; const pose = scenePolicy.typingPose(animationTime / 1000, typing.offset, character.typing); for (const bone of typing.bones) { const value = pose[bone.side][bone.lower ? 'lower' : 'upper']; bone.node.quaternion.copy(bone.base).multiply(TYPING_QUAT.setFromAxisAngle(ROTATION_AXIS_X, value)); } if (typing.head) typing.head.node.quaternion.copy(typing.head.base).multiply(TYPING_QUAT.setFromAxisAngle(ROTATION_AXIS_Y, pose.head)); } for (const item of activeState.attachments) updateAttachment(item); if (cameraFlight) { const t = Math.min(1, (animationTime - cameraFlight.started) / 400), eased = t * (2 - t); camera.position.lerpVectors(cameraFlight.from, cameraFlight.to, eased); controls.target.lerpVectors(cameraFlight.oldTarget, cameraFlight.target, eased); if (t >= 1) { cameraFlight = null; controls.enabled = true; } } controls.update(); renderer.render(world, camera); lastFrameAt = now; dirty = false; }
requestAnimationFrame(animate);
if (window.officeScene) requestRebuild(window.officeScene);
window.office3dRefresh = () => { extensionVisible = true; dirty = true; };
window.office3dLoaded = true; // bundle + WebGL renderer initialised: the extension's 3D toggle checks this
