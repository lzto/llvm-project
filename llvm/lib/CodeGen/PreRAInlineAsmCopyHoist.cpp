//===-- PreRAInlineAsmCopyHoist.cpp - Hoist phys reg copies for inline asm
//-===//
//
// Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
// See https://llvm.org/LICENSE.txt for license information.
// SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
//
//===----------------------------------------------------------------------===//
//
// Problem
// -------
// When a function argument (e.g., $rdi) must survive across an inline asm with
// many clobbers, the register allocator runs into trouble.  Suppose $rdi holds
// the function argument q, and q is only copied to a virtual register AFTER the
// inline asm (because the scheduler placed the COPY there).  The COPY's late
// placement means $rdi's physical live interval covers the asm.  The RA treats
// physical live intervals as hard constraints, so it cannot use $rdi for any
// asm operand.  With 11 clobbered registers and rbp reserved for the frame
// pointer, only {rsi, rdi, r12} remain — but asm operands need all three, and
// $rdi is blocked.  Result: "inline assembly requires more registers than
// available".
//
// Root cause
// ----------
// The live range of the physical register live-in (e.g., $rdi) extends past the
// inline asm solely because the virtual-register COPY of that argument was
// scheduled after the asm.  Converting q to a virtual register before the asm
// ends $rdi's physical liveness early.  But if the virtual register %q is
// simply live from before the asm all the way to its use after the asm, the RA
// still must keep a register reserved for it during the asm — and with tight
// pressure, it spills the asm's own (often rematerializable constant) operands
// instead, generating suboptimal code.
//
// Solution
// --------
// For each such COPY that appears AFTER an inline asm:
//
//   1. Hoist the COPY to just before the asm, ending $rdi's physical liveness
//      before the asm.
//
//   2. Insert an explicit spill of the COPY's virtual destination to a stack
//      slot immediately after the COPY.  This makes the virtual register's
//      live interval end before the asm.
//
//   3. Insert a reload from the stack slot before each post-asm use of the
//      value, replacing uses with a fresh virtual register.  This makes the
//      second piece of the live interval start only when the value is actually
//      needed again.
//
// After this transformation no virtual register is live across the asm, so the
// RA can assign all three non-clobbered registers freely to the asm operands.
// The result matches the code GCC produces: only one stack store/load for q,
// and no spilling of the asm operands themselves.
//
// Safety conditions
// -----------------
//   1. The physical source register is NOT clobbered by the inline asm.
//   2. No instruction between block entry and the COPY writes to that physical
//      register (i.e., the live-in value is still in the register at COPY
//      time).
//   3. The COPY's virtual destination is not used before the asm.
//
//===----------------------------------------------------------------------===//

#include "llvm/CodeGen/MachineFrameInfo.h"
#include "llvm/CodeGen/MachineFunctionPass.h"
#include "llvm/CodeGen/MachineInstrBuilder.h"
#include "llvm/CodeGen/MachineRegisterInfo.h"
#include "llvm/CodeGen/Passes.h"
#include "llvm/CodeGen/TargetInstrInfo.h"
#include "llvm/CodeGen/TargetRegisterInfo.h"
#include "llvm/CodeGen/TargetSubtargetInfo.h"
#include "llvm/InitializePasses.h"
#include "llvm/Support/Debug.h"
#include "llvm/Support/raw_ostream.h"

using namespace llvm;

#define DEBUG_TYPE "pre-ra-inline-asm-copy-hoist"

namespace {

class PreRAInlineAsmCopyHoist : public MachineFunctionPass {
public:
  static char ID;
  PreRAInlineAsmCopyHoist() : MachineFunctionPass(ID) {
    initializePreRAInlineAsmCopyHoistPass(*PassRegistry::getPassRegistry());
  }

  bool runOnMachineFunction(MachineFunction &MF) override;

  StringRef getPassName() const override {
    return "Pre-RA Inline Asm Copy Hoist";
  }
};

} // end anonymous namespace

char PreRAInlineAsmCopyHoist::ID = 0;

INITIALIZE_PASS(PreRAInlineAsmCopyHoist, "pre-ra-inline-asm-copy-hoist",
                "Hoist phys reg copies before inline asm for register "
                "allocation",
                false, false)

FunctionPass *llvm::createPreRAInlineAsmCopyHoistPass() {
  return new PreRAInlineAsmCopyHoist();
}

/// Collect reg units defined (clobbered) by MI into DefUnits.
static void collectPhysRegDefUnits(const MachineInstr &MI,
                                   const TargetRegisterInfo *TRI,
                                   SmallSet<unsigned, 32> &DefUnits) {
  for (const MachineOperand &MO : MI.operands()) {
    if (MO.isReg() && MO.isDef() && MO.getReg().isPhysical()) {
      for (MCRegUnit Unit : TRI->regunits(MO.getReg().asMCReg()))
        DefUnits.insert(static_cast<unsigned>(Unit));
    } else if (MO.isRegMask()) {
      for (unsigned Reg = 1, E = TRI->getNumRegs(); Reg < E; ++Reg)
        if (MO.clobbersPhysReg(Reg))
          for (MCRegUnit Unit : TRI->regunits(MCPhysReg(Reg)))
            DefUnits.insert(static_cast<unsigned>(Unit));
    }
  }
}

/// Returns true if any reg unit of PhysReg is in DefUnits.
static bool overlapsDefUnits(MCPhysReg PhysReg, const TargetRegisterInfo *TRI,
                             const SmallSet<unsigned, 32> &DefUnits) {
  for (MCRegUnit Unit : TRI->regunits(PhysReg))
    if (DefUnits.count(static_cast<unsigned>(Unit)))
      return true;
  return false;
}

bool PreRAInlineAsmCopyHoist::runOnMachineFunction(MachineFunction &MF) {
  const TargetRegisterInfo *TRI = MF.getSubtarget().getRegisterInfo();
  const TargetInstrInfo *TII = MF.getSubtarget().getInstrInfo();
  MachineRegisterInfo &MRI = MF.getRegInfo();
  MachineFrameInfo &MFI = MF.getFrameInfo();
  bool Changed = false;

  for (MachineBasicBlock &MBB : MF) {
    // Collect physical register live-ins for this block.
    SmallSet<MCPhysReg, 16> PhysLiveIns;
    for (const MachineBasicBlock::RegisterMaskPair &LR : MBB.liveins())
      PhysLiveIns.insert(LR.PhysReg);

    if (PhysLiveIns.empty())
      continue;

    // Track reg units overwritten since block entry.
    SmallSet<unsigned, 32> DirtyUnits;

    for (auto It = MBB.begin(), E = MBB.end(); It != E; ++It) {
      MachineInstr &AsmMI = *It;

      // Track which reg units are dirtied by each instruction we pass.
      for (const MachineOperand &MO : AsmMI.operands())
        if (MO.isReg() && MO.isDef() && MO.getReg().isPhysical())
          for (MCRegUnit Unit : TRI->regunits(MO.getReg().asMCReg()))
            DirtyUnits.insert(static_cast<unsigned>(Unit));

      if (!AsmMI.isInlineAsm())
        continue;

      // Collect reg units clobbered by this asm.
      SmallSet<unsigned, 32> AsmClobberUnits;
      collectPhysRegDefUnits(AsmMI, TRI, AsmClobberUnits);
      if (AsmClobberUnits.empty())
        continue;

      // Find COPY instructions after the asm that copy from a physical live-in
      // that is not clobbered by the asm and not yet overwritten.
      SmallVector<MachineInstr *, 4> Candidates;
      for (auto JT = std::next(It); JT != E; ++JT) {
        MachineInstr &Cand = *JT;
        if (!Cand.isCopy())
          continue;

        const MachineOperand &Dst = Cand.getOperand(0);
        const MachineOperand &Src = Cand.getOperand(1);
        if (!Src.getReg().isPhysical() || !Dst.getReg().isVirtual())
          continue;

        MCPhysReg PhysReg = Src.getReg().asMCReg();
        if (!PhysLiveIns.count(PhysReg))
          continue;
        if (overlapsDefUnits(PhysReg, TRI, DirtyUnits))
          continue;
        if (overlapsDefUnits(PhysReg, TRI, AsmClobberUnits))
          continue;

        // Make sure the virtual destination is not used before the asm.
        Register VirtDst = Dst.getReg();
        bool UsedBeforeAsm = false;
        for (auto KT = MBB.begin(); KT != It; ++KT)
          for (const MachineOperand &MO : KT->operands())
            if (MO.isReg() && MO.getReg() == VirtDst) {
              UsedBeforeAsm = true;
              break;
            }
        if (UsedBeforeAsm)
          continue;

        Candidates.push_back(&Cand);
      }

      for (MachineInstr *CopyMI : Candidates) {
        Register VirtReg = CopyMI->getOperand(0).getReg();
        const TargetRegisterClass *RC = MRI.getRegClass(VirtReg);

        LLVM_DEBUG(dbgs() << "PreRAInlineAsmCopyHoist: processing " << *CopyMI
                          << "  before " << AsmMI);

        // Step 1: Hoist the COPY to just before the asm.
        MBB.splice(It, &MBB, CopyMI->getIterator());

        // Step 2: Insert a spill of VirtReg to a stack slot right after the
        // (now-hoisted) COPY.  This ends VirtReg's live interval before the
        // asm.
        int FI = MFI.CreateSpillStackObject(TRI->getSpillSize(*RC),
                                            TRI->getSpillAlign(*RC));
        // StorePos points at the asm; the store is inserted before it.
        auto StorePos = It;
        TII->storeRegToStackSlot(MBB, StorePos, VirtReg, /*isKill=*/false, FI,
                                 RC, VirtReg);
        LLVM_DEBUG(dbgs() << "  inserted spill to fi#" << FI << "\n");

        // Step 3: Replace every post-asm use of VirtReg in this block with a
        // reload from the stack slot inserted just before the use.  This gives
        // each use a fresh, short-lived virtual register that doesn't cross the
        // asm.
        for (auto JT = std::next(It); JT != E; ++JT) {
          MachineInstr &UseMI = *JT;
          bool AnyReplaced = false;
          for (MachineOperand &MO : UseMI.operands()) {
            if (!MO.isReg() || MO.getReg() != VirtReg || MO.isDef())
              continue;
            // Create a new virtual register for this reload.
            Register ReloadReg = MRI.createVirtualRegister(RC);
            TII->loadRegFromStackSlot(MBB, JT, ReloadReg, FI, RC, ReloadReg);
            MO.setReg(ReloadReg);
            AnyReplaced = true;
            LLVM_DEBUG(dbgs() << "  replaced use in " << UseMI
                              << "  with reload " << printReg(ReloadReg, TRI)
                              << " from fi#" << FI << "\n");
            break; // one replacement per instruction (tied operands aside)
          }
          (void)AnyReplaced;
        }

        Changed = true;
      }
    }
  }

  return Changed;
}
