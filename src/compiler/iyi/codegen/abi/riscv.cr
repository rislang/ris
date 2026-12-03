require "../abi"

# ris: the RISC-V C calling convention (psABI, "Integer Calling Convention"
# and "Hardware Floating-point Calling Convention"), for RV64 LP64D and for
# RV32 ILP32 (soft float, ESP32-H2). Modelled on clang's RISCVABIInfo.
#
# * A scalar goes in a register. On RV64 an `i32` is sign-extended whatever
#   its signedness (psABI); an `i8`/`i16` would need the C type's sign, which
#   LLVM types do not carry, so only `Bool` (`i1`) gets an extension.
# * With a hard-float ABI (`flen` > 0), a struct of one or two fields that
#   are a float plus a float or an integer goes in FP and integer registers,
#   cast to a struct of exactly those fields.
# * Any other aggregate up to 2*XLEN bytes goes in integer registers, cast
#   to `iXLEN` or `[2 x iXLEN]`; a larger one is passed by reference (not
#   `byval`) and returned through `sret`.
class Iyi::ABI::RISCV < Iyi::ABI
  # *xlen*: 32 or 64. *flen*: 0 (soft float), 32 or 64 (F or D ABI).
  def initialize(target_machine : LLVM::TargetMachine, @xlen : Int32, @flen : Int32)
    super(target_machine)
  end

  def abi_info(atys : Array(LLVM::Type), rty : LLVM::Type, ret_def : Bool, context : LLVM::Context) : Iyi::ABI::FunctionType
    ret_ty = ret_def ? classify(rty, context, true) : ArgType.direct(context.void)
    arg_tys = atys.map { |aty| classify(aty, context, false) }
    FunctionType.new(arg_tys, ret_ty)
  end

  def align(type : LLVM::Type) : Int32
    align(type, @xlen // 8)
  end

  def size(type : LLVM::Type) : Int32
    size(type, @xlen // 8)
  end

  private def xbytes
    @xlen // 8
  end

  private def classify(type, context, ret)
    case type.kind
    when LLVM::Type::Kind::Integer
      if type == context.int1
        ArgType.direct(type, attr: LLVM::Attribute::ZExt)
      elsif @xlen == 64 && type.int_width == 32
        ArgType.direct(type, attr: LLVM::Attribute::SExt)
      else
        ArgType.direct(type)
      end
    when LLVM::Type::Kind::Float, LLVM::Type::Kind::Double,
         LLVM::Type::Kind::Pointer
      ArgType.direct(type)
    else
      size = size(type)
      if size == 0
        return ArgType.ignore(type)
      end
      if fp_pair = fp_cast(type, context)
        return ArgType.direct(type, fp_pair)
      end
      if size <= 2 * xbytes
        int_x = @xlen == 64 ? context.int64 : context.int32
        cast = if size <= xbytes
                 context.int(@xlen)
               elsif align(type) > xbytes
                 # A 2*XLEN-aligned aggregate starts at an even register.
                 context.int(2 * @xlen)
               else
                 int_x.array(2)
               end
        ArgType.direct(type, cast)
      elsif ret
        ArgType.indirect(type, LLVM::Attribute::StructRet)
      else
        ArgType.indirect(type, nil)
      end
    end
  end

  # The hardware floating-point convention for a small struct: flatten it
  # and, if it holds one float, two floats, or a float and an integer no
  # wider than XLEN, answer the struct of those fields.
  private def fp_cast(type, context)
    return nil if @flen == 0
    fields = [] of LLVM::Type
    return nil unless flatten(type, fields) && 1 <= fields.size <= 2
    floats = fields.count { |f| float?(f) }
    return nil if floats == 0
    fields.each do |f|
      return nil if f.kind == LLVM::Type::Kind::Pointer
      if f.kind == LLVM::Type::Kind::Integer && f.int_width > @xlen
        return nil
      end
    end
    # The cast must keep the original's layout; padding would differ.
    cast = context.struct(fields)
    return nil unless size(cast) == size(type)
    cast
  end

  private def float?(type)
    case type.kind
    when LLVM::Type::Kind::Float  then @flen >= 32
    when LLVM::Type::Kind::Double then @flen >= 64
    else                               false
    end
  end

  private def flatten(type, fields) : Bool
    case type.kind
    when LLVM::Type::Kind::Struct
      type.struct_element_types.all? { |e| flatten(e, fields) }
    when LLVM::Type::Kind::Array
      type.array_size.times { return false unless flatten(type.element_type, fields) }
      true
    when LLVM::Type::Kind::Integer, LLVM::Type::Kind::Pointer
      fields << type
      fields.size <= 2
    when LLVM::Type::Kind::Float, LLVM::Type::Kind::Double
      return false unless float?(type)
      fields << type
      fields.size <= 2
    else
      false
    end
  end
end
