{% skip_file unless flag?(:riscv64) %}

# ris: the fiber context switch for RV64 (LP64D), after aarch64-generic.cr.
# The psABI's callee-saved registers are ra, s0-s11 and fs0-fs11; a0 is kept
# too, so the first resume hands `self` to `fiber_main`. 26 slots of 8 bytes,
# 208 bytes, keep sp 16-byte aligned.
class Fiber
  # :nodoc:
  def makecontext(stack_ptr, fiber_main) : Nil
    @context.stack_top = (stack_ptr - 26).as(Void*)
    @context.resumable = 1

    stack_ptr[-1] = self.as(Void*)       # a0: `self`, fiber_main's argument
    stack_ptr[-26] = fiber_main.pointer  # ra: the first resume returns here
  end

  # :nodoc:
  @[NoInline]
  @[Naked]
  def self.swapcontext(current_context, new_context) : Nil
    #                  a0             , a1
    asm("
    addi  sp, sp, -208
    sd    ra,   0(sp)
    sd    s0,   8(sp)
    sd    s1,  16(sp)
    sd    s2,  24(sp)
    sd    s3,  32(sp)
    sd    s4,  40(sp)
    sd    s5,  48(sp)
    sd    s6,  56(sp)
    sd    s7,  64(sp)
    sd    s8,  72(sp)
    sd    s9,  80(sp)
    sd    s10, 88(sp)
    sd    s11, 96(sp)
    fsd   fs0, 104(sp)
    fsd   fs1, 112(sp)
    fsd   fs2, 120(sp)
    fsd   fs3, 128(sp)
    fsd   fs4, 136(sp)
    fsd   fs5, 144(sp)
    fsd   fs6, 152(sp)
    fsd   fs7, 160(sp)
    fsd   fs8, 168(sp)
    fsd   fs9, 176(sp)
    fsd   fs10, 184(sp)
    fsd   fs11, 192(sp)
    sd    a0,  200(sp)

    sd    sp, 0(a0)          // current_context.stack_top = sp
    {% unless flag?(:without_mt) %}
    fence rw, w              // registers are stored before resumable
    {% end %}
    li    t0, 1
    sd    t0, 8(a0)          // current_context.resumable = 1

    sd    zero, 8(a1)        // new_context.resumable = 0
    ld    sp, 0(a1)          // sp = new_context.stack_top

    ld    a0,  200(sp)
    fld   fs11, 192(sp)
    fld   fs10, 184(sp)
    fld   fs9, 176(sp)
    fld   fs8, 168(sp)
    fld   fs7, 160(sp)
    fld   fs6, 152(sp)
    fld   fs5, 144(sp)
    fld   fs4, 136(sp)
    fld   fs3, 128(sp)
    fld   fs2, 120(sp)
    fld   fs1, 112(sp)
    fld   fs0, 104(sp)
    ld    s11, 96(sp)
    ld    s10, 88(sp)
    ld    s9,  80(sp)
    ld    s8,  72(sp)
    ld    s7,  64(sp)
    ld    s6,  56(sp)
    ld    s5,  48(sp)
    ld    s4,  40(sp)
    ld    s3,  32(sp)
    ld    s2,  24(sp)
    ld    s1,  16(sp)
    ld    s0,   8(sp)
    ld    ra,   0(sp)
    addi  sp, sp, 208
    ret
    ")
  end
end
