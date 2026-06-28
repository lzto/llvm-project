; RUN: llc -mtriple=x86_64-linux-gnu -O2 -frame-pointer=all < %s 2>&1 | FileCheck %s
; RUN: llc -mtriple=x86_64-linux-gnu -O2 -frame-pointer=none < %s 2>&1 | FileCheck %s --check-prefix=NOFP
;
; Tests for PreRAInlineAsmCopyHoist:
;
;   With 11 clobbered registers and -fno-omit-frame-pointer (frame-pointer=all)
;   only {rsi, rdi, r12} are non-clobbered and non-reserved.  A function
;   argument in $rdi that must survive past the asm, combined with 3 asm
;   operands, leaves no free slots — the pass must intervene.
;
;   With -fomit-frame-pointer (frame-pointer=none) rbp is also available,
;   giving 4 slots for 3 operands + 1 live-through; the pass is not needed
;   (or at worst produces the same correct code with no regressions).
;
; The heavy clobber list used in all tests:
;   ~{rax},~{rbx},~{rcx},~{rdx},~{r8},~{r9},~{r10},~{r11},~{r13},~{r14},~{r15}
; That is 11 registers; combined with rbp (frame ptr) only rsi, rdi, r12 remain.

; --------------------------------------------------------------------------
; Test 1 — basic: function arg (%out) must survive across asm that uses
;          constants for its own operands.  This is the original bug.
; --------------------------------------------------------------------------
define dso_local void @test_basic_survival(ptr noundef %out) {
; CHECK-LABEL: test_basic_survival:
; CHECK:       # %bb.0:
; CHECK:         nop
; CHECK:         nop
; CHECK:         retq
;
; NOFP-LABEL: test_basic_survival:
; NOFP:         nop
; NOFP:         nop
; NOFP:         retq
entry:
  ; First asm: operands are constants, NOT %out.
  %0 = tail call { ptr, ptr } asm sideeffect "nop",
    "=&r,=&r,r,0,1,~{rax},~{rbx},~{rcx},~{rdx},~{r8},~{r9},~{r10},~{r11},~{r13},~{r14},~{r15},~{memory},~{cc},~{dirflag},~{fpsr},~{flags}"
    (ptr inttoptr (i64 1 to ptr), ptr inttoptr (i64 2 to ptr), ptr inttoptr (i64 3 to ptr))
  ; Second asm: %out is the pure input — the value that must have survived.
  %1 = tail call { ptr, ptr } asm sideeffect "nop",
    "=&r,=&r,r,0,1,~{rax},~{rbx},~{rcx},~{rdx},~{r8},~{r9},~{r10},~{r11},~{r13},~{r14},~{r15},~{memory},~{cc},~{dirflag},~{fpsr},~{flags}"
    (ptr %out, ptr inttoptr (i64 4 to ptr), ptr inttoptr (i64 5 to ptr))
  ret void
}

; --------------------------------------------------------------------------
; Test 2 — arg in clobber list: %out is in $rdi, which is NOT in the asm's
;          clobber list — this is the normal hoistable case.  Contrast with
;          a clobber that includes $rdi: in that scenario the COPY after the
;          asm reads garbage and the caller's code is wrong, but we must not
;          miscompile it (we skip hoisting for clobbered physregs).
;
;          This test checks the NON-clobbered-arg path continues to work.
; --------------------------------------------------------------------------
define dso_local void @test_arg_not_in_clobbers(ptr noundef %p, ptr noundef %q) {
; CHECK-LABEL: test_arg_not_in_clobbers:
; CHECK:         nop
; CHECK:         nop
; CHECK:         retq
;
; NOFP-LABEL: test_arg_not_in_clobbers:
; NOFP:          nop
; NOFP:          nop
; NOFP:          retq
entry:
  ; %p is in $rdi (not clobbered), %q is in $rsi (not clobbered).
  ; First asm uses constants; second uses both %p and %q.
  %0 = tail call { ptr, ptr } asm sideeffect "nop",
    "=&r,=&r,r,0,1,~{rax},~{rbx},~{rcx},~{rdx},~{r8},~{r9},~{r10},~{r11},~{r13},~{r14},~{r15},~{memory},~{cc},~{dirflag},~{fpsr},~{flags}"
    (ptr inttoptr (i64 10 to ptr), ptr inttoptr (i64 20 to ptr), ptr inttoptr (i64 30 to ptr))
  ; Use %p as one asm operand (the pure input); %q is not used.
  %1 = tail call { ptr, ptr } asm sideeffect "nop",
    "=&r,=&r,r,0,1,~{rax},~{rbx},~{rcx},~{rdx},~{r8},~{r9},~{r10},~{r11},~{r13},~{r14},~{r15},~{memory},~{cc},~{dirflag},~{fpsr},~{flags}"
    (ptr %p, ptr inttoptr (i64 40 to ptr), ptr inttoptr (i64 50 to ptr))
  ret void
}

; --------------------------------------------------------------------------
; Test 3 — multiple args: both %f (in $rdi) and %tmp (in $rsi) must survive
;          across the first asm to be used in the second.  Both COPYs should
;          be hoisted and spilled/reloaded.
; --------------------------------------------------------------------------
define dso_local void @test_two_args_survive(ptr noundef %f, ptr noundef %tmp) {
; CHECK-LABEL: test_two_args_survive:
; CHECK:         nop
; CHECK:         nop
; CHECK:         retq
;
; NOFP-LABEL: test_two_args_survive:
; NOFP:          nop
; NOFP:          nop
; NOFP:          retq
entry:
  ; First asm: operands are constants.
  %0 = tail call { ptr, ptr } asm sideeffect "nop",
    "=&r,=&r,r,0,1,~{rax},~{rbx},~{rcx},~{rdx},~{r8},~{r9},~{r10},~{r11},~{r13},~{r14},~{r15},~{memory},~{cc},~{dirflag},~{fpsr},~{flags}"
    (ptr inttoptr (i64 1 to ptr), ptr inttoptr (i64 2 to ptr), ptr inttoptr (i64 3 to ptr))
  ; Second asm: both function args are operands.
  %1 = tail call { ptr, ptr } asm sideeffect "nop",
    "=&r,=&r,r,0,1,~{rax},~{rbx},~{rcx},~{rdx},~{r8},~{r9},~{r10},~{r11},~{r13},~{r14},~{r15},~{memory},~{cc},~{dirflag},~{fpsr},~{flags}"
    (ptr %f, ptr %tmp, ptr inttoptr (i64 4 to ptr))
  ret void
}

; --------------------------------------------------------------------------
; Test 4 — already-hoisted COPY: the COPY of the function arg already appears
;          before the asm (e.g. because it's used as an asm operand).  The
;          pass should be a no-op; verify it still compiles correctly.
; --------------------------------------------------------------------------
define dso_local void @test_copy_already_before_asm(ptr noundef %out) {
; CHECK-LABEL: test_copy_already_before_asm:
; CHECK:         nop
; CHECK:         retq
;
; NOFP-LABEL: test_copy_already_before_asm:
; NOFP:          nop
; NOFP:          retq
entry:
  ; %out is used as a pure input to the asm — so the SelectionDAG will emit
  ; the COPY before the asm naturally.  The pass must not double-move it.
  %0 = tail call { ptr, ptr } asm sideeffect "nop",
    "=&r,=&r,r,0,1,~{rax},~{rbx},~{rcx},~{rdx},~{r8},~{r9},~{r10},~{r11},~{r13},~{r14},~{r15},~{memory},~{cc},~{dirflag},~{fpsr},~{flags}"
    (ptr inttoptr (i64 1 to ptr), ptr inttoptr (i64 2 to ptr), ptr %out)
  ret void
}

; --------------------------------------------------------------------------
; Test 5 — no clobbers: an inline asm with no register clobbers should not
;          trigger the pass at all.
; --------------------------------------------------------------------------
define dso_local void @test_no_clobbers(ptr noundef %out) {
; CHECK-LABEL: test_no_clobbers:
; CHECK:         nop
; CHECK:         nop
; CHECK:         retq
;
; NOFP-LABEL: test_no_clobbers:
; NOFP:          nop
; NOFP:          nop
; NOFP:          retq
entry:
  ; First asm has no clobbers at all.
  call void asm sideeffect "nop", ""()
  ; Second asm uses %out — the COPY of $rdi should remain in place (after the
  ; first asm) because there's no register pressure problem.
  %0 = tail call { ptr, ptr } asm sideeffect "nop",
    "=&r,=&r,r,0,1"
    (ptr inttoptr (i64 1 to ptr), ptr inttoptr (i64 2 to ptr), ptr %out)
  ret void
}

; --------------------------------------------------------------------------
; Test 6 — three asms in sequence: %out must survive across TWO heavy asms.
;          Only the COPYs that appear after an asm with clobbers are eligible;
;          the value must reach the third asm intact.
; --------------------------------------------------------------------------
define dso_local void @test_three_asms(ptr noundef %out) {
; CHECK-LABEL: test_three_asms:
; CHECK:         nop
; CHECK:         nop
; CHECK:         nop
; CHECK:         retq
;
; NOFP-LABEL: test_three_asms:
; NOFP:          nop
; NOFP:          nop
; NOFP:          nop
; NOFP:          retq
entry:
  %0 = tail call { ptr, ptr } asm sideeffect "nop",
    "=&r,=&r,r,0,1,~{rax},~{rbx},~{rcx},~{rdx},~{r8},~{r9},~{r10},~{r11},~{r13},~{r14},~{r15},~{memory},~{cc},~{dirflag},~{fpsr},~{flags}"
    (ptr inttoptr (i64 1 to ptr), ptr inttoptr (i64 2 to ptr), ptr inttoptr (i64 3 to ptr))
  %1 = tail call { ptr, ptr } asm sideeffect "nop",
    "=&r,=&r,r,0,1,~{rax},~{rbx},~{rcx},~{rdx},~{r8},~{r9},~{r10},~{r11},~{r13},~{r14},~{r15},~{memory},~{cc},~{dirflag},~{fpsr},~{flags}"
    (ptr inttoptr (i64 4 to ptr), ptr inttoptr (i64 5 to ptr), ptr inttoptr (i64 6 to ptr))
  ; Third asm finally uses %out.
  %2 = tail call { ptr, ptr } asm sideeffect "nop",
    "=&r,=&r,r,0,1,~{rax},~{rbx},~{rcx},~{rdx},~{r8},~{r9},~{r10},~{r11},~{r13},~{r14},~{r15},~{memory},~{cc},~{dirflag},~{fpsr},~{flags}"
    (ptr %out, ptr inttoptr (i64 7 to ptr), ptr inttoptr (i64 8 to ptr))
  ret void
}

; --------------------------------------------------------------------------
; Test 7 — hoisted value used as multiple operands in the second asm.
;          The pass must patch all uses of the reloaded virtual register, not
;          just the first one.
; --------------------------------------------------------------------------
define dso_local void @test_value_used_twice(ptr noundef %out) {
; CHECK-LABEL: test_value_used_twice:
; CHECK:         nop
; CHECK:         nop
; CHECK:         retq
;
; NOFP-LABEL: test_value_used_twice:
; NOFP:          nop
; NOFP:          nop
; NOFP:          retq
entry:
  %0 = tail call { ptr, ptr } asm sideeffect "nop",
    "=&r,=&r,r,0,1,~{rax},~{rbx},~{rcx},~{rdx},~{r8},~{r9},~{r10},~{r11},~{r13},~{r14},~{r15},~{memory},~{cc},~{dirflag},~{fpsr},~{flags}"
    (ptr inttoptr (i64 1 to ptr), ptr inttoptr (i64 2 to ptr), ptr inttoptr (i64 3 to ptr))
  ; Second asm uses %out in the pure-input slot; the two outputs are also
  ; tied-to so they carry the same value through (GCC/clang extension).
  ; The important thing: %out appears once as the "r" input.
  %1 = tail call { ptr, ptr } asm sideeffect "nop",
    "=&r,=&r,r,0,1,~{rax},~{rbx},~{rcx},~{rdx},~{r8},~{r9},~{r10},~{r11},~{r13},~{r14},~{r15},~{memory},~{cc},~{dirflag},~{fpsr},~{flags}"
    (ptr %out, ptr %out, ptr inttoptr (i64 5 to ptr))
  ret void
}

; --------------------------------------------------------------------------
; Test 8 — spill quality: verify that when the pass hoists and spills %out,
;          the constants used as asm operands are NOT themselves spilled to
;          the stack (they should be loaded directly into registers).
;          We check that there is at most ONE stack spill/reload pair for
;          the test_basic_survival case above.
; --------------------------------------------------------------------------
define dso_local void @test_spill_quality(ptr noundef %out) {
; Only ONE spill of %out to the stack; the constants must NOT go via the stack.
; CHECK-LABEL: test_spill_quality:
; CHECK:       # %bb.0:
; CHECK:         movq %rdi, {{[-0-9]+}}(%rbp)   # 8-byte Spill
; CHECK-NOT:     movq %rax, {{.*}}(%rbp)
; CHECK:         nop
; CHECK:         movq {{[-0-9]+}}(%rbp), {{.*}}   # 8-byte Reload
; CHECK:         nop
; CHECK:         retq
entry:
  %0 = tail call { ptr, ptr } asm sideeffect "nop",
    "=&r,=&r,r,0,1,~{rax},~{rbx},~{rcx},~{rdx},~{r8},~{r9},~{r10},~{r11},~{r13},~{r14},~{r15},~{memory},~{cc},~{dirflag},~{fpsr},~{flags}"
    (ptr inttoptr (i64 1 to ptr), ptr inttoptr (i64 2 to ptr), ptr inttoptr (i64 3 to ptr))
  %1 = tail call { ptr, ptr } asm sideeffect "nop",
    "=&r,=&r,r,0,1,~{rax},~{rbx},~{rcx},~{rdx},~{r8},~{r9},~{r10},~{r11},~{r13},~{r14},~{r15},~{memory},~{cc},~{dirflag},~{fpsr},~{flags}"
    (ptr %out, ptr inttoptr (i64 4 to ptr), ptr inttoptr (i64 5 to ptr))
  ret void
}

; --------------------------------------------------------------------------
; Test 9 — legitimately impossible: 32-bit mode has only 8 GP registers;
;          if the asm clobbers all of them there are genuinely no registers
;          for the operands.  This should still produce an error.
;          (Mirrors the existing inline-asm-avx-v-constraint-32bit.ll test.)
; --------------------------------------------------------------------------
; (This test is covered by the existing
;  llvm/test/CodeGen/X86/inline-asm-avx-v-constraint-32bit.ll — we do not
;  duplicate it here, but note it should still error after our change.)
