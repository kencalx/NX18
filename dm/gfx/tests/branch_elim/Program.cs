// BranchElimination keeps a branch whose target's phi takes different values from the branching block and from the block it falls through to (S2Arm df2c0ccbc, ported to NX 18):
// A ends with a conditional branch to L, B (A's next) is only an unconditional branch to L. With a phi in L that gives A and B different values, the branch picks the value, so removing
// it sent A's path through B and the phi took B's value. Plain IR blocks, no game code.
using System;
using Ryujinx.Graphics.Shader.IntermediateRepresentation;
using Ryujinx.Graphics.Shader.Translation.Optimizations;

static class Program
{
    static int failed, passed;

    static void Check(bool ok, string what)
    {
        if (ok) passed++;
        else { failed++; Console.WriteLine("FAIL: " + what); }
    }

    // a: BranchIfTrue cond -> l, next b; b: Branch -> l; l: phi(a: aSrc, b: bSrc) when both are given
    static (BasicBlock A, BasicBlock L, bool Removed) Run(Operand aSrc, Operand bSrc, bool comment = false)
    {
        BasicBlock a = new(0), b = new(1), l = new(2);
        Operand label = new(OperandType.Label, 2), cond = new(OperandType.LocalVariable, 1);
        a.Operations.AddLast(new Operation(Instruction.BranchIfTrue, label, cond));
        a.Next = b; a.Branch = l;
        b.Operations.AddLast(new Operation(Instruction.Branch, label));
        b.Next = l;
        if (aSrc != null && bSrc != null)
        {
            PhiNode phi = new(l, new Operand(OperandType.LocalVariable, 2));
            phi.AddSource(a, aSrc); phi.AddSource(b, bSrc);
            l.Operations.AddFirst(phi);
            if (comment) l.Operations.AddFirst(new CommentNode("a comment before the phi"));
        }
        bool removed = BranchElimination.RunPass(a);
        return (a, l, removed);
    }

    static int Main()
    {
        var (a, l, removed) = Run(new Operand(OperandType.Constant, 0), new Operand(OperandType.Constant, 1));
        Check(!removed && ReferenceEquals(a.Branch, l), "a branch whose target's phi gives the branching and the fall-through block different values is kept");
        (a, l, removed) = Run(new Operand(OperandType.Constant, 0), new Operand(OperandType.Constant, 1), comment: true);
        Check(!removed && ReferenceEquals(a.Branch, l), "a comment before the phi does not hide it");
        (a, _, removed) = Run(new Operand(OperandType.Constant, 1), new Operand(OperandType.Constant, 1));
        Check(removed && a.Branch == null, "a branch whose target's phi gives both the same value is removed, as before");
        (a, _, removed) = Run(null, null);
        Check(removed && a.Branch == null, "a branch to a target without a phi is removed, as before");
        Console.WriteLine($"branch elimination: {passed} passed, {failed} failed");
        return failed == 0 ? 0 : 1;
    }
}
