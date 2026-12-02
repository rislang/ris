# ris: def signatures (SPEC 7.7).
#
# An old-form signature `def f(x : T) : R` is refused, in every file the
# library's included: the error names the new form and carries the whole
# rewritten signature as its edit, so `ris check --fix` turns it into the
# new form (`SignatureRewrite`, which makes every such edit of a file at
# once): `x : T` becomes `x: T` and `: R` becomes `-> R`, the union kept as
# written. The rewrite is mechanical: errors are members of R in both forms.
#
# Runs after the type declarations, over every written def, called or not.
require "../tools/signature_rewrite"

class Iyi::RisDefSignatureChecker
  def initialize(@program : Program)
    @sources = {} of String => Array(Char)?
    @line_starts = {} of String => Array(Int32)
  end

  def run : Nil
    check_owner(@program)
    @program.file_modules.each_value { |file_module| check_owner(file_module) }
  end

  private def check_owner(type : Type) : Nil
    check_defs(type)
    if type.is_a?(ModuleType) && !type.is_a?(Program) && !type.is_a?(FileModule)
      check_defs(type.metaclass)
    end
    type.types?.try &.each_value { |nested| check_owner(nested) }
  end

  private def check_defs(type : Type) : Nil
    type.defs.try &.each_value do |defs_with_metadata|
      defs_with_metadata.each do |item|
        a_def = item.def
        next if a_def.iyi_from_artifact?
        if old = a_def.ris_old_signature
          refuse_old_form(a_def, old)
        end
      end
    end
  end

  private def refuse_old_form(a_def : Def, old : RisOldSignature) : Nil
    start = old.start
    filename = start.filename
    return unless filename.is_a?(String)
    return unless chars = source(filename)
    starts = @line_starts[filename]
    return unless range = SignatureRewrite.span(chars, starts, old)
    from, to = range

    replacement = chars[from...to].join
    text = replacement
    SignatureRewrite.edits(chars, starts, old).sort_by! { |edit| -edit[0] }.each do |(edit_from, edit_to, written)|
      replacement = replacement[0, edit_from - from] + written + replacement[(edit_to - from)..]
    end

    # Nothing to rewrite (`*rest : *T`): not an old form this refuses.
    return if replacement == text && a_def.ris_arrow_type
    shown = "#{a_def.name}#{replacement.starts_with?('(') ? "" : " "}#{replacement}"
    message = "old def signature: write `def #{shown}` (SPEC 7.7)"
    message += "; `ris check --fix` makes the edit" if replacement != text
    report = TypeException.new(message, start.line_number, start.column_number, filename, to - from)
    report.suggestion = replacement if replacement != text
    raise report
  end

  private def source(filename : String) : Array(Char)?
    @sources.fetch(filename) do
      text = File.read(filename) rescue nil
      chars = text.try { |t| t.valid_encoding? ? t.chars : nil }
      @line_starts[filename] = SignatureRewrite.line_starts(chars) if chars
      @sources[filename] = chars
    end
  end
end
