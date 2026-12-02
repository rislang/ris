# ris: def signatures (SPEC 7.7).
#
# An old-form signature `def f(x : T) : R` written in a user file gets a
# warning whose edit is the whole rewritten signature, so `ris check --fix`
# turns it into the new form: `x : T` becomes `x: T` and `: R` becomes
# `-> R`, the union kept as written. The rewrite is mechanical: errors are
# members of R in both forms.
#
# Runs after the type declarations, over every written def, called or not.
class Iyi::RisDefSignatureChecker
  # The old form warns only in `ris check types` (and its `--fix`): a `ris
  # run` of an old file stays as quiet as it was.
  class_property? warn_old_form = false

  def initialize(@program : Program)
    @sources = {} of String => Array(Char)?
    @line_starts = {} of String => Array(Int32)
  end

  def run : Nil
    return unless self.class.warn_old_form?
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
        next if a_def.iyi_from_artifact? || a_def.ris_arrow_type
        if old = a_def.ris_old_signature
          warn_old_form(a_def, old)
        end
      end
    end
  end

  private def warn_old_form(a_def : Def, old : RisOldSignature) : Nil
    start = old.start
    filename = start.filename
    return unless filename.is_a?(String)
    warnings = @program.warnings
    return if warnings.ignore_warning_due_to_location?(start)
    # The library (std/, src/ris/) keeps the old form until its own port.
    full = File.expand_path(filename)
    return if library.any? { |dir| full.starts_with?(dir) }
    return unless chars = source(filename)

    from = offset(filename, start)
    to = offset(filename, old.stop) + 1
    return unless 0 <= from < to <= chars.size

    edits = [] of {Int32, Int32, String}
    old.restrictions.each do |restriction|
      next unless location = restriction.location
      next unless location.filename == filename
      at = offset(filename, location)
      next unless from < at < to
      if colon = colon_span(chars, from, at)
        edits << {colon[0], at, ": "}
      end
    end

    if (return_type = old.return_type) && (location = return_type.location) && location.filename == filename
      at = offset(filename, location)
      if from <= at < to && (colon = colon_span(chars, from, at))
        # `def f : R`: the span starts at the colon, after the name's space,
        # which the arrow then keeps.
        edits << {colon[0], at, colon[0] == from ? "-> " : " -> "}
      end
    end

    text = chars[from...to].join
    replacement = text
    edits.sort_by! { |edit| -edit[0] }.each do |(edit_from, edit_to, written)|
      replacement = replacement[0, edit_from - from] + written + replacement[(edit_to - from)..]
    end

    shown = "#{a_def.name}#{replacement.starts_with?('(') ? "" : " "}#{replacement}"
    message = "old def signature: write `def #{shown}` (SPEC 7.7)"
    suggestion = nil
    if replacement != text
      message += "; `ris check --fix` makes the edit"
      suggestion = replacement
    end
    report = TypeException.new(message, start.line_number, start.column_number, filename, to - from)
    report.suggestion = suggestion
    report.warning = true
    warnings.add_report(report, start)
  end

  # The span of ` : ` before the restriction at *at*: from the first space
  # before the colon to *at*. Nil when no colon stands there.
  private def colon_span(chars : Array(Char), from : Int32, at : Int32) : {Int32, Int32}?
    i = at - 1
    while i > from && chars[i].in?(' ', '\t')
      i -= 1
    end
    return nil unless chars[i]? == ':'
    j = i
    while j > from && chars[j - 1].in?(' ', '\t')
      j -= 1
    end
    {j, at}
  end

  @library : Array(String)?

  private def library : Array(String)
    @library ||= IyiPath.default_paths.map { |entry| File.expand_path(entry) + "/" }
  end

  private def source(filename : String) : Array(Char)?
    @sources.fetch(filename) do
      text = File.read(filename) rescue nil
      chars = text.try { |t| t.valid_encoding? ? t.chars : nil }
      if chars
        starts = [0]
        chars.each_with_index { |char, i| starts << i + 1 if char == '\n' }
        @line_starts[filename] = starts
      end
      @sources[filename] = chars
    end
  end

  private def offset(filename : String, location : Location) : Int32
    starts = @line_starts[filename]
    line = starts[location.line_number - 1]? || starts.last
    line + location.column_number - 1
  end
end
