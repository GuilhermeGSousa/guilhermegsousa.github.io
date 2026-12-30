---
title: Motion Matching Crowds
description: How many characters can we get my 5 year old laptop to animate?
tags: [Animation]
---

I have a 5 year old laptop with an RTX 3060, and its doing its best. It can't exactly run GTA 6, but unfornatly for it I like to push it to its limits. I also think motion matching is cool, so today we'll see how many characters we can get it to animate!

## Good ol' Motion Matching
This post deserves a short explanation of what motion matching is and how it works. The idea is fairly straightforward: every so often, we find the frame in a set of animation that matches what a character is doing the closest, and we play from there. 

![A query describing the current pose and desired path is matched against motion capture frames, and playback jumps to the closest one](/images/posts/motion-matching-crowds/motion-matching.svg)

- Each frame of motion capture becomes a vector of 27 numbers:
  - 2 foot positions (6) and 2 foot velocities (6)
  - hip velocity (3)
  - 3 future trajectory positions on the ground plane (6) and 3 facing directions (6)
- The query is the same vector, built from the current pose and the path the player is asking for.
- Features are normalised and weighted first, otherwise the ones with the largest units win.
- The loss is a squared distance. The search is brute force over every frame, giving up on a frame as soon as it is worse than the best so far:

```rust
let mut sum = 0.0;
for (((feature, offset), divisor), target) in
    features.iter().zip(offset).zip(divisors).zip(query)
{
    let difference = (feature - offset) / divisor - target;
    sum += difference * difference;
    if sum >= best {
        return None;
    }
}
```

![The motion matching pipeline: search a feature database, advance the frame number, and look up the pose in an animation database](/images/posts/motion-matching-crowds/motion-matching-pipeline.svg)

- Three jobs, at two different rates:
  - **Search**: every 0.1 s, or sooner when the requested path changes sharply and settles
  - **Advance**: every frame, move to the next frame of the clip
  - **Look up**: every frame, read the pose of the current frame
- A jump would pop, so inertialization keeps the offset between the old and new pose and decays it with a spring.
- The catch is memory: both databases grow with every clip added. That is also what makes it awkward to put on a GPU.

## Learned Motion Matching
[D. Holden et al](https://theorangeduck.com/media/uploads/other_stuff/Learned_Motion_Matching.pdf) introduced a powerful 

![The same pipeline with the Projector, Stepper and Decompressor networks replacing search, advance and lookup, and no databases](/images/posts/motion-matching-crowds/learned-motion-matching.svg)

- The state is no longer a frame number. It is 27 features plus a 32-value latent, so 59 floats per character.
- The latent holds what the features miss, such as what the arms are doing. A fourth network, the Compressor, learns it during training and is then thrown away.
- All of them are plain fully connected layers, 512 wide, with ReLU at runtime. For a 65-bone skeleton:

| Network | Input → output | Hidden layers | Weights | Runs |
|---|---|---|---|---|
| Stepper | 59 → 59 | 2 | 323k | every frame |
| Decompressor | 59 → 981 | 1 | 532k | every frame |
| Projector | 27 → 59 | 4 | 830k | on a search |

- 981 outputs = 65 bones × 15 (position 3, rotation 6, velocity 3, angular velocity 3) + 6 for the root velocity.
- The Stepper predicts a rate of change, not the next state, so advancing is an Euler step. It is trained on its own rollouts, so it learns to live with its own errors:

```python
def rollout(self, start):
    states = [start]
    for _ in range(1, STEPPER_WINDOW):
        states.append(states[-1] + self.seconds_per_frame * self.network(states[-1]))
    return torch.stack(states, dim=1)
```

- The Projector learns to imitate the search: take a real frame, add noise, and train on the true nearest neighbour:

```python
queries = self.noisy_queries()
nearest = self.states[torch.cdist(queries, self.features).argmin(dim=1)]
predicted = self.network(queries)
```

- The trade in the paper's locomotion example: memory drops from 52.1 MB to 5.3 MB, but a frame goes from 9 µs to 197 µs on the CPU.
- So on a CPU it is slower. But it is now a fixed amount of matrix multiplication with no database to search, which is exactly what a GPU wants.

## Crowds
- The budget: 60 fps is 16.7 ms for everything, drawing included.
- On the CPU, my learned motion matching node takes about 0.09 ms per character, or 0.24 ms when it searches. 10,000 characters would take 0.9 s of CPU time per frame.
- The amount of maths: Stepper + Decompressor is 855k multiply-adds per character. For 10,000 characters at 60 fps that is about 513 billion per second, before any searches.
- The rule I built around: the CPU uploads inputs and never reads anything back. No bone entities, no animation graph, no pose on the CPU.

![One frame: the CPU uploads inputs, then on the GPU a compute pass steps, searches and poses every character, and the render pass skins them from a GPU buffer](/images/posts/motion-matching-crowds/gpu-pipeline.svg)

### What the CPU sends

- 112 bytes per character per frame, about 1.1 MB for 10,000:

```rust
#[repr(C)]
struct CharacterInput {
    world: [f32; 16],
    dt: f32,
    substeps: u32,
    substep_seconds: f32,
    play_rate: f32,
    blend_halflife: f32,
    same_state_tolerance: f32,
    flags: u32,
    palette: u32, // where this character's bones start in the shared palette
    padding: [u32; 4],
}
```

- A character that searches adds one 112-byte row of query features and 16 bytes to say who it belongs to.
- The CPU still decides *when* to search, because that depends on the requested path.

### What stays on the GPU

- One set of storage buffers per model, indexed by character slot. They start at 64 slots and double, copying the old contents across.
  - **State**: features and latent
  - **Poses** and **offsets**: the pose on screen, and the inertialization offsets
  - **Scratch A and B**: layer outputs. Layers ping-pong between the two, so no layer needs its own buffer
- The weights, biases and input scaling of all three networks are packed into a single `array<vec4<f32>>`. Each layer is a small uniform of offsets into it.
- wgpu's default limit of 128 MiB per storage binding is the hard cap: at 64 bytes per bone and 65 bones, that is 32,263 characters.

### One compute pass

- The whole frame is one function. Every line is a dispatch, or a loop of them:

```rust
pipelines.dispatch(pass, Pass::Start, &bound.stepped, slots, 1);
for _ in 0..self.most_substeps {
    bound.run(pass, pipelines, model, Role::Stepper, slots);
    pipelines.dispatch(pass, Pass::Integrate, &bound.stepped, slots, 1);
}
if searches > 0 {
    pipelines.dispatch(pass, Pass::Query, &bound.stepped, searches, 1);
    bound.run(pass, pipelines, model, Role::Projector, searches);
    pipelines.dispatch(pass, Pass::Jump, &bound.projected, searches, 1);
}
bound.run(pass, pipelines, model, Role::Decompressor, slots);
pipelines.dispatch(pass, Pass::Pose, &bound.pose, model.bones, slots);
pipelines.dispatch(pass, Pass::PaletteWalk, &bound.palette, slots, 1);
pipelines.dispatch(pass, Pass::PaletteBind, &bound.palette, model.bones, slots);
```

- `run` is one dispatch per layer: 3 for the Stepper, 5 for the Projector, 2 for the Decompressor. A frame with a search and one substep is 17 dispatches, whether there are 10 characters or 10,000.
- Each dispatch reads what the previous one wrote. wgpu tracks buffer usage and inserts the barriers.

### Step

- `integrate` is the Euler step, on the rates the Stepper left in scratch:

```rust
for (var i = 0u; i < model.state4; i = i + 1u) {
    let next = state[row + i] + values[rates + i] * seconds;
    state[row + i] = next;
    finite = finite && is_finite(next);
}
```

- A network can blow up, and the CPU would never know. If a value is not finite after the last substep, the character restarts from a known good state and blends out of the pose it was showing.

### Search

- The search runs on a compact list. `searches` maps row → character slot, so the Projector, the most expensive network, only runs for the characters that need it.
- The query mixes two sources: the path comes from the CPU, and the pose features come from the state already on the GPU. A per-feature mask picks between them without branching:

```rust
queries[row + i] = select(state[held + i], queries[row + i], uploaded);
```

- The Projector always returns something, so `jump` checks that it is worth taking: closer to the query than the current state, and far enough from it to matter.

```rust
let nearer = search.has_trajectory == 0u || from_query < held_from_query;
if nearer && moved > input.same_state_tolerance {
    for (var i = 0u; i < model.state4; i = i + 1u) {
        state[row + i] = values[candidate + i];
    }
    character.flags |= JUMPED;
    characters[slot] = character;
}
```

- Searches have to be spread out. If everyone searches on the same frame, that frame costs about twice as much (24.3 ms against 12.5 ms for 10,000).
- Bug worth telling: the search timer used to restart from the *late* frame, so every long frame pulled more characters into step. 1,500 characters went from 500 searches in their worst frame to all 1,500 within six seconds. The fix keeps each timer's phase:

```rust
let late = -self.search_timer;
self.search_timer = settings.search_period - late % settings.search_period;
```

### Pose

- One thread per bone. It rebuilds the rotation from the two columns the Decompressor outputs, then applies inertialization.
- On a jump, store the difference between the pose on screen and the new one. Every frame after, decay it with a critically damped spring:

```rust
fn decay(value: vec3<f32>, velocity: vec3<f32>, halflife: f32, dt: f32) -> Decayed {
    let y = 4.0 * LN_2 / (halflife + DAMPING_EPSILON) / 2.0;
    let j1 = velocity + value * y;
    let fade = exp(-y * dt);
    return Decayed((value + j1 * dt) * fade, (velocity - j1 * (y * dt)) * fade);
}
```

### Bone matrices

- A child bone needs its parent's matrix, so this cannot be one thread per bone. Instead it is one thread per *character*, walking its bones in order. Parents always come before children in the skeleton:

```rust
for (var bone = 0u; bone < model.bones; bone = bone + 1u) {
    let shown = poses[first + bone];
    let parent = bones[bone].parent;
    let local = local_matrix(shown.translation.xyz, shown.rotation, bones[bone].rest_scale);
    if parent < 0 {
        palette[input.palette + bone] = input.world * local;
    } else {
        palette[input.palette + bone] = palette[input.palette + u32(parent)] * local;
    }
}
```

- A second dispatch, back to one thread per bone, multiplies in the inverse bind matrices in place. Doing it in the walk would break the children, which need the parent's matrix without it.

### Drawing

- Every palette lives in one storage buffer, so the only per-instance vertex data is a single `u32`: where the character's bones start.

```rust
pose_transform += palette[instance.palette + model.bone_indices[i]] * model.bone_weights[i];
```

- The character's world transform is already in its palette. Characters that share a mesh and a material are one instanced draw.

## Speeding up the kernel
- The first version worked, but 10,000 characters took 57 ms.
- GPU timestamps at 4,000 characters: 98.5% of the compute pass was the dense layers. Everything else together (integrate, query, jump, pose, palette) was about 0.2 ms.
- The first kernel was the obvious one: a thread computes one output of one character.

```rust
let weights = layer.rows_at + output * layer.inputs4;
let first = row * layer.source_stride;
var sum = 0.0;
for (var i = 0u; i < layer.inputs4; i = i + 1u) {
    sum += dot(net[weights + i], source[first + i]);
}
```

- The maths is fine, the reads are not. Neighbouring outputs read the same inputs again, and neighbouring characters read the same weights again.

![Before, a thread computed one output of one character; after, it computes four outputs of sixteen characters from shared reads](/images/posts/motion-matching-crowds/kernel-tiling.svg)

- The fix is tiling: one thread computes 4 outputs for 16 characters. Each step of the loop loads a 4 × 4 block of weights once and uses it for all 16:

```rust
for (var i = 0u; i < layer.inputs4; i = i + 1u) {
    let across = transpose(mat4x4<f32>(
        net[weights.x + i],
        net[weights.y + i],
        net[weights.z + i],
        net[weights.w + i],
    ));
    sums0 += across * inputs(rows0, i); // characters 0 to 3
    sums1 += across * inputs(rows1, i); // characters 4 to 7
    sums2 += across * inputs(rows2, i); // characters 8 to 11
    sums3 += across * inputs(rows3, i); // characters 12 to 15
}
```

- Counting reads for one 4 × 16 tile, per step of the loop:
  - before: 64 threads × (1 weight + 1 input) = 128 `vec4` reads
  - after: 4 weights + 16 inputs = 20 `vec4` reads
  - 6.4× fewer reads for the same 256 multiply-adds
- A workgroup is 8 × 4 threads, so it covers 32 outputs of 64 characters.
- What did not work: the same tile written as loops over a local `array<vec4<f32>, 16>`. The results were correct, but it took 65 ms, no faster than the original. The driver did not seem to unroll it. Four named matrices and no inner loop did the trick.
- Edge case: when the character count is not a multiple of 16, the last tile clamps its rows to the last one, so it repeats work instead of writing past the buffer.
- Small trap: ReLU is done by testing bits instead of `max(x, 0.0)`, because `max` may turn a NaN into 0 and hide it from the restart check above.

### Results

- Benchmark frame time, with 65 bones, a simple mesh and a 1280 × 720 target, on the RTX 3060 Laptop:

| Characters | Before | After | Before, all searching | After, all searching |
|---|---|---|---|---|
| 100 | 1.26 ms | 1.01 ms | 1.81 ms | 1.37 ms |
| 1,000 | 6.24 ms | 1.92 ms | 11.68 ms | 2.76 ms |
| 10,000 | 57.0 ms | 12.5 ms | 109.5 ms | 24.3 ms |

- In the actual demo at 1080p: 10,000 characters in 12.8 ms, with coarser meshes in the distance.
- What limits it now:
  - drawing: past 10,000 characters, it becomes the bottleneck again
  - substeps: the character that needs the most sets the count for everyone, so one slow frame makes the next one more expensive
  - no culling: characters behind the camera are animated and drawn too
- What it gives up: no pose on the CPU means no attachments, no IK and no root motion. It is for crowds, and the main character stays on the CPU.
