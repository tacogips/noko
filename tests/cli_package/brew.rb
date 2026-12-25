# frozen_string_literal: true

# A fake Homebrew for tests/cli_package/check.py. It evaluates a rendered
# formula as Ruby and follows the rules listed in
# docs/migration/noko-cli-package.md section 1. It has no network code and
# never looks for the real brew. Run with /usr/bin/ruby --disable-gems.
#
#   ruby brew.rb PREFIX ASSETS install|upgrade|link|unlink|uninstall|test|list NAME
#
# Formulas are read from PREFIX/tap/Formula/NAME.rb. A download URL below
# https://github.com/ is a file below ASSETS.

require 'digest'
require 'fileutils'
require 'tmpdir'

class Refused < StandardError; end

def refuse(message)
  raise Refused, message
end

HOST_CPU = (`/usr/bin/uname -m`.strip == 'arm64' ? :arm64 : :x86_64)
MACOS = { big_sur: 11, monterey: 12, ventura: 13, sonoma: 14, sequoia: 15, tahoe: 26 }.freeze

def host_macos
  `/usr/bin/sw_vers -productVersion`.strip.split('.').first.to_i
end

# What bin means inside a formula: a path in text, and a place to install to.
class BinDir
  def initialize(path, source = nil)
    @path = path
    @source = source
  end

  def install(*names)
    refuse 'bin.install outside install' unless @source
    FileUtils.mkdir_p(@path)
    names.each do |name|
      from = File.join(@source, name)
      refuse "bin.install: #{name} is not a file of the archive" unless File.file?(from) && !File.symlink?(from)
      FileUtils.mv(from, File.join(@path, name))
    end
  end

  def to_s
    @path
  end
end

class Formula
  class << self
    attr_reader :fields, :test_block

    def inherited(child)
      super
      child.instance_variable_set(:@fields, depends: [], urls: [], keg_only: false)
    end

    def desc(text)
      @fields[:desc] = text
    end

    def homepage(text)
      @fields[:homepage] = text
    end

    def license(text)
      @fields[:license] = text
    end

    def keg_only(reason)
      refuse "unknown keg_only reason #{reason.inspect}" unless reason == :versioned_formula
      @fields[:keg_only] = true
    end

    def depends_on(requirement)
      @fields[:depends] << requirement
    end

    def on_macos
      yield
    end

    def on_arm
      yield if HOST_CPU == :arm64
    end

    def on_intel
      yield if HOST_CPU == :x86_64
    end

    def url(text)
      @fields[:urls] << { url: text }
    end

    def sha256(text)
      refuse 'sha256 without url' if @fields[:urls].empty?
      @fields[:urls].last[:sha256] = text
    end

    def test(&block)
      @test_block = block
    end
  end

  attr_reader :version

  def initialize(version, bin, home)
    @version = version
    @bin = bin
    @home = home
  end

  def bin
    @bin
  end

  def shell_output(command)
    output = IO.popen({ 'HOME' => @home, 'PATH' => '/usr/bin:/bin' }, command, unsetenv_others: true, &:read)
    refuse "#{command} exited #{$?.exitstatus.inspect}" unless $?.success?
    output
  end

  def assert_equal(expected, actual)
    refuse "expected #{expected.inspect}, got #{actual.inspect}" unless expected == actual
  end
end

# Homebrew's Formulary.class_s.
def class_name_of(name)
  class_name = name.capitalize
  class_name.gsub!(/[-_.\s][a-zA-Z0-9]/) { |matched| matched[-1].upcase }
  class_name.tr!('+', 'x')
  class_name.sub!(/(.)@(\d)/, '\\1AT\\2')
  class_name
end

class Brew
  def initialize(prefix, assets)
    refuse 'PREFIX and ASSETS must be absolute' unless prefix.start_with?('/') && assets.start_with?('/')
    FileUtils.mkdir_p(File.join(prefix, 'bin'))
    @prefix = File.realpath(prefix)
    @assets = File.realpath(assets)
    @cellar = File.join(@prefix, 'Cellar')
    @bin = File.join(@prefix, 'bin')
  end

  Loaded = Struct.new(:name, :klass, :url, :sha256, :version)

  def load_formula(name)
    refuse "unusable formula name #{name.inspect}" unless name =~ /\A[a-z0-9@.-]+\z/
    path = File.join(@prefix, 'tap', 'Formula', "#{name}.rb")
    refuse "no formula #{name}" unless File.file?(path)
    namespace = Module.new
    namespace.module_eval(File.read(path), path)
    expected = class_name_of(name)
    refuse "#{name}.rb does not define #{expected}" unless namespace.const_defined?(expected, false)
    klass = namespace.const_get(expected, false)
    fields = klass.fields
    refuse 'a formula needs desc, homepage and license' unless fields[:desc] && fields[:homepage] && fields[:license]
    fields[:depends].each { |requirement| check_requirement(requirement) }
    refuse 'exactly one url must apply to this machine' unless fields[:urls].length == 1
    url = fields[:urls].first[:url]
    version = url[%r{/releases/download/v([0-9]+\.[0-9]+\.[0-9]+)/}, 1]
    refuse "no version in #{url}" unless version
    Loaded.new(name, klass, url, fields[:urls].first[:sha256], version)
  end

  def check_requirement(requirement)
    refuse "unknown requirement #{requirement.inspect}" unless requirement.is_a?(Hash) && requirement.length == 1
    key, value = requirement.first
    case key
    when :arch
      refuse "requires #{value}" unless value == HOST_CPU
    when :macos
      refuse "unknown macOS #{value.inspect}" unless MACOS.key?(value)
      refuse "requires macOS #{value}" unless host_macos >= MACOS[value]
    else
      refuse "unknown requirement #{key.inspect}"
    end
  end

  def rack(name)
    File.join(@cellar, name)
  end

  def versions(name)
    return [] unless File.directory?(rack(name))

    Dir.children(rack(name)).sort_by { |v| v.split('.').map(&:to_i) }
  end

  def installed
    return [] unless File.directory?(@cellar)

    Dir.children(@cellar).select { |name| !versions(name).empty? }.sort
  end

  def siblings(name)
    family = name.split('@').first
    installed.select { |other| other != name && other.split('@').first == family }
  end

  # The links in PREFIX/bin that point into the rack of `name`.
  def links_of(name)
    Dir.children(@bin).map { |file| File.join(@bin, file) }.select do |path|
      File.symlink?(path) && File.expand_path(File.readlink(path), @bin).start_with?("#{rack(name)}/")
    end
  end

  def linked?(name)
    !links_of(name).empty?
  end

  def unlink(name)
    links_of(name).each { |path| File.delete(path) }
  end

  # Every conflict is found before anything changes, so a refusal keeps the
  # links that were there.
  def link(name, version)
    source = File.join(rack(name), version, 'bin')
    files = Dir.children(source).sort
    family = siblings(name) + [name]
    owned = family.flat_map { |other| links_of(other) }
    files.each do |file|
      target = File.join(@bin, file)
      next unless File.exist?(target) || File.symlink?(target)

      refuse "#{target} is in the way" unless owned.include?(target)
    end
    family.each { |other| unlink(other) }
    files.each do |file|
      File.symlink("../Cellar/#{name}/#{version}/bin/#{file}", File.join(@bin, file))
    end
  end

  # Downloads, checks and unpacks into a new keg without linking it. A failure
  # leaves no keg.
  def pour(formula)
    keg = File.join(rack(formula.name), formula.version)
    prefix = 'https://github.com/'
    refuse "refusing URL #{formula.url}" unless formula.url.start_with?(prefix)
    relative = formula.url[prefix.length..-1]
    refuse "refusing URL #{formula.url}" if relative.split('/').include?('..')
    asset = File.join(@assets, relative)
    refuse "download failed: #{formula.url}" unless File.file?(asset)
    refuse 'SHA-256 mismatch' unless Digest::SHA256.file(asset).hexdigest == formula.sha256
    FileUtils.mkdir_p(File.join(@prefix, 'tmp'))
    Dir.mktmpdir('pour.', File.join(@prefix, 'tmp')) do |work|
      stage = File.join(work, 'stage')
      staged_keg = File.join(work, 'keg')
      FileUtils.mkdir_p([stage, staged_keg])
      refuse 'tar failed' unless system('/usr/bin/tar', '-xzf', asset, '-C', stage)
      entries = Dir.children(stage)
      stage = File.join(stage, entries.first) if entries.length == 1 && File.directory?(File.join(stage, entries.first))
      staged_bin = File.join(staged_keg, 'bin')
      formula.klass.new(formula.version, BinDir.new(staged_bin, stage), work).install
      refuse 'the keg is empty' unless File.directory?(staged_bin) && !Dir.children(staged_bin).empty?
      Dir.children(staged_bin).each { |file| File.chmod(0o555, File.join(staged_bin, file)) }
      FileUtils.mkdir_p(rack(formula.name))
      File.rename(staged_keg, keg)
    end
  end

  def install(name)
    formula = load_formula(name)
    refuse "#{name} is already installed" unless versions(name).empty?

    pour(formula)
    # A keg-only versioned formula stays unlinked while a sibling is installed.
    return if formula.klass.fields[:keg_only] && !siblings(name).empty?

    link(name, formula.version)
  end

  def upgrade(name)
    formula = load_formula(name)
    old = versions(name)
    refuse "#{name} is not installed" if old.empty?
    return puts("#{name} #{formula.version} already installed") if old.include?(formula.version)

    pour(formula)
    was_linked = linked?(name)
    link(name, formula.version) if was_linked
    old.each { |version| FileUtils.rm_rf(File.join(rack(name), version)) }
  end

  def latest(name)
    version = versions(name).last
    refuse "#{name} is not installed" unless version
    version
  end

  def link_command(name)
    link(name, latest(name))
  end

  def uninstall(name)
    latest(name)
    unlink(name)
    FileUtils.rm_rf(rack(name))
  end

  def run_test(name)
    formula = load_formula(name)
    version = latest(name)
    block = formula.klass.test_block
    refuse 'no test block' unless block
    Dir.mktmpdir('test.') do |home|
      bin = BinDir.new(File.join(rack(name), version, 'bin'))
      formula.klass.new(version, bin, home).instance_exec(&block)
    end
  end

  def list
    installed.each do |name|
      versions(name).each { |version| puts "#{name} #{version} #{linked?(name) ? 'linked' : 'unlinked'}" }
    end
  end
end

begin
  prefix, assets, verb, name = ARGV
  brew = Brew.new(prefix.to_s, assets.to_s)
  case verb
  when 'install' then brew.install(name)
  when 'upgrade' then brew.upgrade(name)
  when 'link' then brew.link_command(name)
  when 'unlink' then brew.unlink(name)
  when 'uninstall' then brew.uninstall(name)
  when 'test' then brew.run_test(name)
  when 'list' then brew.list
  else refuse "unknown command #{verb.inspect}"
  end
rescue Refused, SyntaxError, NameError, ArgumentError, SystemCallError => e
  warn "brew: #{e.class}: #{e.message}"
  exit 1
end
