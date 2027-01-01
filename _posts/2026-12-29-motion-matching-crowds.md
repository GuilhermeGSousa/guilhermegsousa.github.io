---
title: Motion Matching Crowds
description: How many characters can we get my 5 year old laptop to animate?
tags: [Animation]
math: true
---

My laptop is 5 years old, has an RTX 3060, and is doing its best. It won't be running GTA 6 any time soon, but unfortunately for it, I like pushing it to its limits. I also think motion matching is cool, so today we're putting the two together: how many motion matched characters can it animate at 60 fps?

This post describes the work I've done on my own engine [Concerto](https://github.com/GuilhermeGSousa/concerto), but I'll make the concepts here as engine agnostic as possible.

## Good ol' Motion Matching
This post deserves a short explanation of what motion matching is and how it works. The idea is fairly straightforward: we want to animate a character using one or more animation clips. To do this, every so often, we find the frame in a set of animation clips that matches what a character is doing the closest, and we play from there.

Whenever we want to make a motion matching query, we extract a feature vector from whatever the character's current state is. Usually this state, i.e. the *query vector*, is composed of bone positions and/or velocities (usually feet and hips), and future trajectory points, positions and facing on the ground plane, computed from the animation's root motion.

Each feature is normalized and weighted, and a squared distance loss is used to pick the most similar pose in the database:

$$
i^* = \arg\min_i \sum_{j} \left( w_j \, \frac{q_j - x_{i,j}}{\sigma_j} \right)^2
$$

where $$q_j$$ is feature $$j$$ of the query, $$x_{i,j}$$ is the same feature at frame $$i$$ of the database, $$\sigma_j$$ is its standard deviation and $$w_j$$ is its weight.

![A query vector next to a database of feature vectors, with the lowest-loss vector highlighted](/images/posts/motion-matching-crowds/motion-matching.svg)
*The query vector is compared with every vector in the database, and the one with the lowest loss is the match.*

This leaves us with 3 stages of motion matching:
- **Search**: every *dt*, or whenever the character's state changes sharply or by any other heuristic, we find the pose that best matches the query.
- **Advance**: every frame, we move to the next frame of the clip. If you reach the end of the clip, you'll want to run another search.
- **Look up**: every frame, we look up the pose for the current frame and we apply it onto our skinned mesh.

You might be thinking, this is pretty obvious. You pick a frame and you play it from there. I assure you however that establishing this is very relevant for the next stages.

![The motion matching pipeline: search a feature database, advance the frame number, and look up the pose in an animation database](/images/posts/motion-matching-crowds/motion-matching-pipeline.svg)
*The motion matching pipeline. The state is just a frame number: a search sets it, advancing increments it, and the lookup turns it into a pose.*

## Learned Motion Matching
Motion matching relies on two databases: the Feature database (maps a feature vector to a frame + animation pair) and the Animation database (effectively, your collection of animations). What if you could get away with storing neither of these two? [D. Holden et al](https://theorangeduck.com/media/uploads/other_stuff/Learned_Motion_Matching.pdf) introduced a powerful new concept that takes a learned approach to replace the **Search**, **Advance** and **Look up**.

We replace these 3 by dense neural networks:
- **Projector**: Replaces "Search". It works by converting the query vector into the *full state*. We'll describe the full state as the query vector, plus the *latent vector*. This is a representation learned through training of the character's state, which will include information that the query vector may not have (like arm positions and rotations).
- **Decompressor**: Replaces "Look up". It converts the *full state* into a pose. This effectively means you no longer need to hold animation clips in memory to pose a skinned mesh.
- **Stepper**: Replaces "Advance", by predicting the rate of change of each feature of the *full state*. We use it to advance the *full state* in time.

![The same pipeline with the Projector, Stepper and Decompressor networks replacing search, advance and lookup, and no databases](/images/posts/motion-matching-crowds/learned-motion-matching.svg)
*The learned version of the pipeline. Each network replaces one stage, and neither database is needed at runtime.*

The paper goes into more detail on how each of these networks can be trained, which I won't do here. Their results also mention significant memory gains (52.1 MB to 5.3 MB), but increased frame times. On LaFAN, I'm getting 0.115ms per character on average. That's around 145 characters @60fps.

These are rookie numbers, we can make number go up.

## Crowds

We want to go faster here, to do so we'll make some assumptions on what to expect of a "crowd" character:
- No animation post process needed (namely IK)
- Nothing on the CPU needs to know the pose (so no swords attached to hands)
- No root motion, the character is moved by the game

You might be wondering why we don't just run classic motion matching on the GPU, or bake our animations into textures, like many other crowd solutions do. The answer to both is memory. Either way, the animation data has to live in VRAM, and it grows with every clip we add. VRAM is a precious commodity, best left to rendering. Our networks, on the other hand, take up around 7 MB, and adding more clips doesn't make them any bigger.

The amount of calculations is also fixed now, around 855k multiply-adds per character. Thankfully for us GPUs are pretty good at this. Under these assumptions we can run both motion matching and skinning on the GPU, with no CPU readback needed. Let's see how far this gets us, here's the plan.

![One frame: the CPU uploads inputs, then on the GPU a compute pass steps, searches and poses every character, and the render pass skins them from a GPU buffer](/images/posts/motion-matching-crowds/gpu-pipeline.svg)
*One frame of the crowd. The CPU only uploads inputs; stepping, searching, posing and skinning all happen on the GPU.*

### What the CPU sends

Every frame, we send 112 bytes per character, which is about 1.1 MB for 10,000 of them:

```rust
#[repr(C)]
struct CharacterInput {
    world: [f32; 16],
    dt: f32,
    // How many times to run the Stepper (which was trained at a fixed frame rate)
    substeps: u32,
    substep_seconds: f32,
    play_rate: f32,
    blend_halflife: f32,
    same_state_tolerance: f32,
    flags: u32,
    palette: u32, // where this character's bones start in the crowd's shared bone buffer
    padding: [u32; 4],
}
```
{: data-lang="Rust"}

A character that searches will need to send another 112 bytes of data over to the GPU. The CPU still decides when to run a search (which usually depends on player input or some other character input) and computes the trajectory.

### What stays on the GPU

Everything else! Each model gets one set of storage buffers, where every character owns a slot:
- **State**: the *full state* of each character, so its features and its latent vector.
- **Poses**: the pose currently on screen.
- **Offsets**: what we need to blend smoothly after a search. More on this later.
- **Scratch**: two buffers that hold the outputs of the network layers. Each layer reads from one and writes to the other, then they swap, so we don't need a buffer per layer.

The networks live on the GPU too. The weights and biases of all three are packed into a single big `array<vec4<f32>>`, and each layer is just a handful of offsets into it.

There is a hard limit to all this. By default, wgpu won't let you bind more than 128 MiB of a storage buffer at once. At 64 bytes per bone and 65 bones per character, that leaves us with 32,263 characters. I think we'll manage.

### One compute pass

With all the data in place, animating the crowd is a single compute pass. Every line here is a dispatch, or a few of them:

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
{: data-lang="Rust"}

If you squint, this is the same pipeline from before: we **advance** with the Stepper, **search** with the Projector, and **look up** with the Decompressor. `run` goes through a network one layer at a time, with one dispatch per layer.

A frame with a search and a single substep is 17 dispatches, and this is the nice part: it's 17 dispatches for 10 characters, and it's 17 dispatches for 10,000.

Let's go through each step.

### Step

The Stepper gives us the rate of change of the *full state*, so all that's left is to integrate it:

```rust
for (var i = 0u; i < model.state4; i = i + 1u) {
    let next = state[row + i] + values[rates + i] * seconds;
    state[row + i] = next;
    finite = finite && is_finite(next);
}
```
{: data-lang="WGSL"}

Notice the `is_finite` check. Networks can blow up, and since we never read anything back, the CPU would have no idea. If any value stops being finite, we restart the character from a known good state, and blend out of whatever pose it was showing.

### Search

Not every character searches on every frame, and the Projector is the most expensive of the three networks. So instead of running it for everyone, the CPU uploads a compact list of the characters that are due for a search, and we only run it for those.

The query itself comes from two places. The desired path is uploaded by the CPU, while the pose features are already on the GPU, sitting in the character's state. We pick one or the other for each feature:

```rust
queries[row + i] = select(state[held + i], queries[row + i], uploaded);
```
{: data-lang="WGSL"}

The Projector will always give us an answer, but that doesn't mean we should take it. We only jump if the result is closer to the query than what we're already playing, and if it's different enough from it to be worth the trouble:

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
{: data-lang="WGSL"}

One thing to watch out for is *when* characters search. As we start to get large numbers of characters, it's important to spread out searching characters across multiple frames!

### Pose

The Decompressor leaves us with a position, a rotation and velocities for each bone. We could show this pose directly, but every time a character jumps to a new state you'd see it pop.

To hide this we use ✨ *inertialization* ✨. When a character jumps, we store the difference between the pose on screen and the new one. Then on every frame we add that difference on top of the new pose, while decaying it to zero with a critically damped spring:

```rust
fn decay(value: vec3<f32>, velocity: vec3<f32>, halflife: f32, dt: f32) -> Decayed {
    let y = 4.0 * LN_2 / (halflife + DAMPING_EPSILON) / 2.0;
    let j1 = velocity + value * y;
    let fade = exp(-y * dt);
    return Decayed((value + j1 * dt) * fade, (velocity - j1 * (y * dt)) * fade);
}
```
{: data-lang="WGSL"}

Each bone can be handled on its own, so this runs with one thread per bone.

### Bone matrices

So far our poses are relative to each bone's parent, but to draw anything we need to know where bones are in the world. That means a bone can't be computed before its parent, and we can no longer use one thread per bone.

Instead, we use one thread per *character*, and walk through its bones in order. Parents always come before their children in the skeleton, so by the time we get to a bone, its parent is ready:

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
{: data-lang="WGSL"}

The result goes into the crowd's shared bone buffer, the *palette*, which we'll use to skin the mesh. It's still missing the inverse bind matrices, which we multiply in with a second dispatch. We can't do it during the walk, since children need their parent's matrix without it.

### Drawing

Since all characters share that one buffer, the only thing the vertex shader needs to know about a character is where its bones start, which is provided by the `CharacterInput` we saw earlier.

```rust
pose_transform += palette[instance.palette + model.bone_indices[i]] * model.bone_weights[i];
```
{: data-lang="WGSL"}

The character's world transform is already baked into its palette, so there's nothing else to send. Every character that shares a mesh and a material is drawn with a single instanced draw call.

## Speeding up the kernel

At this point, we're now sitting at 2k characters @60fps. A good crowd, much better than the 140 something characters from before, but we can do better.

We are now spending ~98.5% (!) of the compute pass running the network layers. If we want more characters, this is the one place to look.

My first kernel was the obvious one. Each thread computes one output, for one character:

```rust
let weights = layer.rows_at + output * layer.inputs4;
let first = row * layer.source_stride;
var sum = 0.0;
for (var i = 0u; i < layer.inputs4; i = i + 1u) {
    sum += dot(net[weights + i], source[first + i]);
}
```
{: data-lang="WGSL"}

There's nothing wrong with the maths here, the problem is the memory. We have thousands of characters running the same inference on the same networks. After computing the outputs for a given character, we load up all the same weights again for the next character, and we do the same thing. We're reading the same things over and over and over again.

![Before, a thread computed one output of one character; after, it computes four outputs of sixteen characters from shared reads](/images/posts/motion-matching-crowds/kernel-tiling.svg)
*Filling the same 4 × 16 tile of outputs, before and after. Sharing weights and inputs cuts the reads per step from 128 to 20.*

The fix is *tiling*: have each thread do more work, so it can reuse what it reads. Here, a thread computes a tile of 4 outputs for 16 characters at once. I didn't do any tuning of tile size though, the trade off is many small threads vs fewer chonky ones. This is the whole kernel, slightly simplified: I left out the input scaling, and it only handles outputs in multiples of 4 and characters in multiples of 16.

```rust
const LANES = vec4<u32>(0u, 1u, 2u, 3u);

// The same 4 inputs, for 4 characters
fn inputs(rows: vec4<u32>, i: u32) -> mat4x4<f32> {
    let at = rows * layer.source_stride + i;
    return mat4x4<f32>(source[at.x], source[at.y], source[at.z], source[at.w]);
}

// Stores 4 outputs, for 4 characters
fn write(rows: vec4<u32>, quad: u32, sums: mat4x4<f32>) {
    let bias = net[layer.bias_at + quad];
    for (var row = 0u; row < 4u; row = row + 1u) {
        var sum = sums[row] + bias;
        if layer.activation == RELU {
            sum = max(sum, vec4<f32>(0.0));
        }
        sink[rows[row] * layer.sink_stride + quad] = sum;
    }
}

@compute @workgroup_size(8, 4, 1)
fn dense(@builtin(global_invocation_id) id: vec3<u32>) {
    // 1. Find our tile
    let quad = id.x;
    let first = id.y * 16u;
    let characters = arrayLength(&sink) / layer.sink_stride;
    if quad >= layer.outputs4 || first >= characters {
        return;
    }
    let rows0 = first + LANES;
    let rows1 = first + 4u + LANES;
    let rows2 = first + 8u + LANES;
    let rows3 = first + 12u + LANES;
    let weights = layer.rows_at + (quad * 4u + LANES) * layer.inputs4;

    // 2. Multiply
    var sums0 = mat4x4<f32>();
    var sums1 = mat4x4<f32>();
    var sums2 = mat4x4<f32>();
    var sums3 = mat4x4<f32>();
    for (var i = 0u; i < layer.inputs4; i = i + 1u) {
        let across = transpose(mat4x4<f32>(
            net[weights.x + i],
            net[weights.y + i],
            net[weights.z + i],
            net[weights.w + i],
        ));
        sums0 += across * inputs(rows0, i);
        sums1 += across * inputs(rows1, i);
        sums2 += across * inputs(rows2, i);
        sums3 += across * inputs(rows3, i);
    }

    // 3. Write the results
    write(rows0, quad, sums0);
    write(rows1, quad, sums1);
    write(rows2, quad, sums2);
    write(rows3, quad, sums3);
}
```
{: data-lang="WGSL"}

That's a lot of code, so let's break it down.

First, each thread has to **find its tile**. `id.x` picks which 4 outputs we compute, and `id.y` picks which 16 characters we compute them for. We split those characters into 4 groups of 4, `rows0` to `rows3`, because 4 is the magic number on a GPU: it's the size of a `vec4`, and of each side of a `mat4x4`. `weights` is where the weights of each of our 4 outputs start. Workgroups come in a fixed size, so some threads will land outside of the layer, and those have nothing to do.

Then we **multiply**. Everything is stored as `vec4`s, so each step of the loop goes through 4 inputs at once. We load the weights connecting those 4 inputs to our 4 outputs, which gives us a 4 × 4 matrix. WGSL builds matrices out of columns and our weights are stored as rows, hence the `transpose`. `inputs` builds a second matrix, where each column holds the 4 inputs of one character. Multiply the two, and each column of the result has the 4 outputs of one character. The important part is that we only load `across` once, and use it for all 16 characters.

Finally, we **write the results**. For each character we add the bias, apply the ReLU if the layer has one, and store the 4 outputs.

Let's count the `vec4` reads needed for one of these tiles, at each step of the loop. Before, we needed 64 threads, each reading 1 weight and 1 input, so 128 reads. Now a single thread reads 4 weights and 16 inputs, so 20 reads. That's 6.4 times fewer, for exactly the same maths.

You might be wondering why I wrote out `sums0` to `sums3` by hand instead of using a loop. I did try that first, with a local `array<vec4<f32>, 16>`. The results were correct, but it was no faster than where we started. My best guess is that the driver wasn't unrolling the loop. It's not pretty, but four matrices with no inner loop did the trick.

One last trap if you're writing your own: I used `max` for the ReLU here because it's easier to read, but be careful with it. If a value is NaN, `max` is allowed to return 0, which would hide a broken network from the `is_finite` check we did earlier. My actual kernel tests the bits of the number instead.

### Results

So how many characters can we run at 60 fps now? With 65 bones per character and a simple mesh, drawn at 1280 × 720, we're sitting at 11k characters @60fps, over 5 times more characters, just from changing the way we read memory. At this point, drawing becomes the bottleneck!

This also doesn't come for free. Since the CPU never sees the pose, we can't attach a sword to a hand, run IK, or use root motion to move the character. That's fine for a crowd, but I'd still keep the main character on the CPU.