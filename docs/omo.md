Typing `ultrawork` is essentially invoking the **executor agent** inside the Oh‑My‑Open‑Code (OMOC) stack, and what happens next depends on whether a Sisyphus plan exists, whether you're inside a repo with `.sisyphus/`, and whether a plan is currently active.

To make this concrete and useful, here’s what actually happens under the hood and what you see as a user.

---

## 🧩 What happens when you type `ultrawork`
`ultrawork` is the **step‑executor** in the OMOC workflow. When you run it:

### 1. It checks for a `.sisyphus/` directory  
If that directory exists, it means:
- A plan has been generated (usually by Prometheus)
- State exists (e.g., `state.json`)
- There are pending steps to execute

If `.sisyphus/` exists, `ultrawork` loads the plan and state.

### 2. It looks for the next unexecuted step  
It reads `plan.yaml` and finds the next step that:
- Has not been marked complete  
- Has not errored  
- Is not skipped  

This is where the “Sisyphus” metaphor comes in: it pushes the next boulder up the hill.

### 3. It executes that step using OpenCode  
This is the key distinction:

- **Ultrawork does not edit files itself.**
- It **delegates** the actual code changes to the OpenCode engine.

So the flow is:

**Ultrawork → OpenCode → file edits / commands / tests**

### 4. It writes updated state back into `.sisyphus/`  
After the step completes, it updates:
- `state.json` (progress, errors, metadata)
- `runs/` (logs)
- `artifacts/` (outputs from the step)

### 5. It prints a summary  
You’ll typically see:
- Step number  
- Step description  
- What files were changed  
- Whether the step succeeded  
- Whether the next step is ready  

---

## 🧭 What happens if you type `ultrawork` with no plan?
If there is **no** `.sisyphus/` directory:

- Ultrawork has nothing to execute.
- It will tell you there is no active plan.
- It will suggest generating one (usually via `prometheus plan` or `omoc plan`).

This is how you know you’re *not* in OMOC mode.

---

## 🧭 What happens if you type `ultrawork` inside a repo with `.sisyphus/` but the plan is complete?
You’ll get something like:

> All steps complete. Nothing to do.

This is how you know the plan is finished.

---

## 🧭 What happens if you type `ultrawork` during an error state?
If a previous step failed, you’ll see:

- The error summary  
- The failing step  
- A prompt to fix the issue manually or regenerate the plan  

Ultrawork will not proceed until the error is resolved or the plan is updated.

---

## 🧩 How to know whether you’re using OMOC or plain OpenCode
The simplest rule:

### **If `ultrawork` does anything meaningful, you are in OMOC.**  
Plain OpenCode has no concept of:
- plans  
- steps  
- `.sisyphus/`  
- execution state  
- multi‑step workflows  

If `ultrawork` runs, you are in the OMOC orchestration layer.

---

## 🧠 Why this matters for your workflow
Given your current DSLabs → Rust migration, you’re using:

- **Prometheus** to generate the plan  
- **Ultraworker** to execute the plan  
- **OpenCode** to apply the actual edits  
- **Sisyphus** to store state  

So typing `ultrawork` is the “continue the plan” button.

---

If you want, I can map your entire DSLabs → Rust conversion into a clean, multi‑phase Sisyphus plan so that `ultrawork` becomes a deterministic, repeatable executor rather than a firehose of edits.




Yes — once a plan exists, **`/start-work` is the UI‑level trigger that begins executing it**, and it maps to the same underlying mechanism as running `ultrawork` in the terminal. They’re two entry points into the same executor.

---

## How `/start-work` fits into the workflow
`/start-work` is the **chat‑side command** that tells the OMOC stack:

- load the existing `.sisyphus/plan.yaml`
- read `.sisyphus/state.json`
- find the next incomplete step
- execute it using the OpenCode engine
- update state and logs
- return a summary of what happened

It’s the same behavior as typing `ultrawork` in a shell, just exposed through the chat interface.

---

## When `/start-work` works vs. when it doesn’t
### It works when:
- A plan already exists (`.sisyphus/plan.yaml`)
- You’re inside a repo that has been initialized by OMOC
- The plan has remaining steps

### It won’t do anything when:
- No plan exists yet  
- The plan is already complete  
- The `.sisyphus/` directory is missing or corrupted  

In those cases, you’ll get a message telling you to generate a plan first.

---

## How `/start-work` and `ultrawork` differ in practice
They differ only in **where** you trigger execution:

- `ultrawork` → terminal command  
- `/start-work` → chat command  

Both call the same executor agent and both rely on the `.sisyphus` directory.

---

## Why this matters for your workflow
Given your DSLabs → Rust migration, this gives you two modes:

- **Terminal-driven execution** (more control, better logs)  
- **Chat-driven execution** (faster iteration, easier to monitor)  

You can switch between them freely because they share the same state.

---

If you want, I can show you the cleanest pattern for alternating between planning (`/plan`) and execution (`/start-work`) so you never lose state or accidentally regenerate a plan.

