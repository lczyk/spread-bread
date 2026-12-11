#!/usr/bin/env ruby
# Build every published image for one arch and save them all into one OCI
# image layout, <out-dir>/oci, each under the ref name "<flavour>-<ver>".
# Layers are gzipped once here, and one layout means a layer the flavours
# share is stored once. Next to it goes digests.json, mapping
# "<flavour>:<ver>" to the image's config digest (hack/config_digest.rb).
# That identifies the image's content, so the publish step can compare it
# with what ghcr already has without the layout.
#
# Usage:
#   build_images.rb <arch> <out-dir>          build + save
#   build_images.rb --load <arch> <out-dir>   load a saved layout into docker

require "fileutils"
require "json"
require_relative "build_config"
require_relative "config_digest"
require_relative "oci_layout"

Dir.chdir(File.expand_path("..", __dir__))

load = ARGV.delete("--load")
arch, out = ARGV
abort "usage: build_images.rb [--load] <arch> <out-dir>" unless arch && out && ARGV.size == 2

def run(*cmd)
  system(*cmd) or abort "build_images: #{cmd.join(" ")} failed"
end

layout = File.join(out, "oci")
images = BuildConfig::PUBLISHED_FLAVOURS.product(BuildConfig::VERSIONS)

if load
  images.each do |flavour, ver|
    puts "==> loading #{flavour}:#{ver}-#{arch}"
    run("skopeo", "copy", "--quiet", "oci:#{layout}:#{flavour}-#{ver}", "docker-daemon:#{flavour}:#{ver}-#{arch}")
  end
  exit
end

# Emulated builds are ~single-core and the per-version chains are
# independent, so build two at a time; past that they only contend for the
# runner's cores. -O keeps each image's log whole.
run("make", "-j2", "-O", *BuildConfig::PUBLISHED_FLAVOURS.map { |f| "build-#{f}" }, "ARCH=#{arch}")

FileUtils.rm_rf(layout)
FileUtils.mkdir_p(out)

digests = images.to_h do |flavour, ver|
  name = "#{flavour}-#{ver}"
  puts "==> saving #{flavour}:#{ver}-#{arch}"
  run("skopeo", "copy", "--quiet", "docker-daemon:#{flavour}:#{ver}-#{arch}", "oci:#{layout}:#{name}")
  ["#{flavour}:#{ver}", ConfigDigest.of(OciLayout.config(layout, name))]
end

File.write(File.join(out, "digests.json"), JSON.pretty_generate(digests) + "\n")
