#!/usr/bin/env ruby
# Slices of config.yaml for ci and the test scripts. Apart from
# build_config.rb because that file is hashed into the image cache keys, and
# what ci runs where has no bearing on the images.
#
# Usage:
#   matrix.rb versions | arches | flavours   one space-separated line
#   matrix.rb lxd-flavours                   the flavours packed for LXD
#   matrix.rb pin <NAME>                     one pin
#   matrix.rb ci                             <name>=<json> lines for $GITHUB_OUTPUT

require "json"
require_relative "build_config"

# arm64 runners take armhf too: most of them run armv7 userland natively.
RUNNERS = Hash.new("ubuntu-24.04").merge("arm64" => "ubuntu-24.04-arm", "armhf" => "ubuntu-24.04-arm").freeze

# Only flavours with a yaml have an lxd backend to use the packs.
def lxd_flavours
  templates = File.expand_path("../templates", __dir__)
  BuildConfig::PUBLISHED_FLAVOURS.select do |flavour|
    BuildConfig::VERSIONS.any? { |ver| File.exist?(File.join(templates, "#{flavour}-#{ver}.yaml.in")) }
  end
end

# Matrix entries for the workflows. Native arches run the test suite and get
# LXD packs; the emulated ones only get a login check.
def ci
  lanes = BuildConfig::ARCHES.map { |arch| {"runner" => RUNNERS[arch], "arch" => arch} }
  native, emulated = lanes.partition { |lane| BuildConfig::NATIVE_ARCHES.include?(lane["arch"]) }
  emulated_images = emulated.map { |lane| lane.merge("qemu" => true, "login" => true) }
  {
    "arches" => BuildConfig::ARCHES,
    "native" => native,
    "images" => native.map { |lane| lane.merge("lxd" => true) } + emulated_images,
    "emulated-images" => emulated_images,
  }
end

case ARGV
in ["versions"] then puts BuildConfig::VERSIONS.join(" ")
in ["arches"] then puts BuildConfig::ARCHES.join(" ")
in ["flavours"] then puts BuildConfig::PUBLISHED_FLAVOURS.join(" ")
in ["lxd-flavours"] then puts lxd_flavours.join(" ")
in ["pin", name] then puts BuildConfig.pin(name)
in ["ci"] then ci.each { |name, value| puts "#{name}=#{JSON.generate(value)}" }
else abort "usage: matrix.rb versions | arches | flavours | lxd-flavours | pin <NAME> | ci"
end
