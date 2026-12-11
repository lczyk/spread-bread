#!/usr/bin/env ruby
# Publish the multiarch images to a registry, skipping tags whose images are
# already there. "Already there" means every arch's config digest (from
# build_images.rb's digests.json) matches what the tag points at, so a tag
# left half-done by an earlier failed release is pushed again.
#
# Usage:
#   publish_images.rb plan <dir> <repo> <plan.json>   read-only: decide what to push
#   publish_images.rb push <dir> <repo> <plan.json>   push the planned tags
#   publish_images.rb sign <repo> <plan.json> [--dry-run]
#
# <dir> holds the downloaded artefacts: image-digests-<arch>/digests.json for
# plan, images-<arch>/oci (build_images.rb's OCI layout) for push. <repo> is
# e.g. ghcr.io/lczyk/spread-bread. sign signs pushed tags; skipped ones are
# only signed if their existing signature doesn't verify.

require "digest"
require "json"
require "open3"
require_relative "build_config"
require_relative "config_digest"
require_relative "oci_layout"

# Tags pushed at once. Each push is mostly waiting on the registry.
PUSH_JOBS = 4

def run(*cmd)
  system(*cmd) or abort "publish_images: #{cmd.join(" ")} failed"
end

# Raw bytes from the registry, or nil if the reference doesn't exist. Other
# failures are retried: reading one as "missing" would re-push for nothing.
def skopeo_raw(ref, *flags)
  err = nil
  3.times do |attempt|
    sleep(2**attempt) if attempt > 0
    out, err, status = Open3.capture3("skopeo", "inspect", "--raw", *flags, "docker://#{ref}")
    return out if status.success?
    return nil if err.include?("manifest unknown")
  end
  abort "publish_images: skopeo inspect #{ref} failed: #{err}"
end

# Our arch name -> [docker architecture, variant or nil], e.g. armhf -> [arm, v7].
def docker_platform(arch) = BuildConfig.platform(arch).split("/").values_at(1, 2)

def arch_of(platform)
  BuildConfig::ARCHES.find do |arch|
    want, variant = docker_platform(arch)
    platform["architecture"] == want && (variant.nil? || platform["variant"] == variant)
  end || platform["architecture"]
end

# The arch -> config digest map a tag points at, and its manifest list digest.
def remote(repo, tag)
  flavour, ver = tag.split(":")
  raw = skopeo_raw("#{repo}/#{flavour}:#{ver}") or return [{}, nil]
  configs = JSON.parse(raw).fetch("manifests", []).filter_map do |m|
    config = skopeo_raw("#{repo}/#{flavour}@#{m["digest"]}", "--config") or next
    [arch_of(m.fetch("platform", {})), ConfigDigest.of(config)]
  end
  [configs.to_h, "sha256:#{Digest::SHA256.hexdigest(raw)}"]
end

def plan(dir, repo, out)
  local = Dir[File.join(dir, "image-digests-*", "digests.json")].to_h do |f|
    [File.basename(File.dirname(f)).delete_prefix("image-digests-"), JSON.parse(File.read(f))]
  end
  abort "publish_images: no image-digests-*/digests.json under #{dir}" if local.empty?

  tags = local.values.flat_map(&:keys).uniq.sort
  # One thread per tag: each lookup is a handful of sequential registry calls.
  remotes = tags.map { |tag| Thread.new { remote(repo, tag) } }.map(&:value)
  result = tags.zip(remotes).to_h do |tag, (have, digest)|
    push = have != local.transform_values { |d| d.fetch(tag) }
    puts "#{push ? "push" : "skip"} #{tag}"
    [tag, {"push" => push, "digest" => digest}]
  end
  File.write(out, JSON.pretty_generate(result) + "\n")

  any = result.values.any? { |t| t["push"] }
  File.write(ENV["GITHUB_OUTPUT"], "push=#{any}\n", mode: "a") if ENV["GITHUB_OUTPUT"]
end

# Stitch one tag's per-arch images into an image index and push it. The
# layers are already gzipped in the layouts, so this only uploads, and only
# the blobs the registry lacks. Returns the pushed index digest.
def push_tag(dir, repo, arches, tag)
  flavour, ver = tag.split(":")
  name = "#{flavour}-#{ver}"
  layouts = arches.to_h do |arch|
    arch_name, variant = docker_platform(arch)
    platform = {"architecture" => arch_name, "os" => "linux"}
    platform["variant"] = variant if variant
    [platform, File.join(dir, "images-#{arch}", "oci")]
  end
  merged = File.join(dir, "merged", name)
  digest = OciLayout.merge(layouts, name, merged)
  digest_file = "#{merged}.digest"
  out, status = Open3.capture2e("skopeo", "copy", "--all", "--preserve-digests", "--retry-times", "3",
                                "--digestfile", digest_file, "oci:#{merged}:#{name}", "docker://#{repo}/#{flavour}:#{ver}")
  puts "==> #{tag}", out
  raise "skopeo copy of #{tag} failed" unless status.success?
  pushed = File.read(digest_file).strip
  raise "#{tag} was pushed as #{pushed}, not #{digest}" unless pushed == digest
  digest
end

def push(dir, repo, plan_file)
  plan = JSON.parse(File.read(plan_file))
  arches = Dir[File.join(dir, "images-*")].map { |d| File.basename(d).delete_prefix("images-") }.sort
  queue = Queue.new
  plan.each { |tag, entry| queue << tag if entry["push"] }
  queue.close
  failed = []
  PUSH_JOBS.times.map do
    Thread.new do
      while (tag = queue.pop)
        begin
          plan[tag]["digest"] = push_tag(dir, repo, arches, tag)
        rescue => e
          failed << "#{tag}: #{e.message}"
        end
      end
    end
  end.each(&:join)
  abort "publish_images: #{failed.join("; ")}" unless failed.empty?
  File.write(plan_file, JSON.pretty_generate(plan) + "\n")
end

def sign(repo, plan_file, dry_run)
  identity = "^https://github\\.com/#{repo.split("/", 2).last}/\\.github/workflows/"
  JSON.parse(File.read(plan_file)).each do |tag, entry|
    digest = entry["digest"] or abort "publish_images: no digest for #{tag}"
    ref = "#{repo}/#{tag.split(":").first}@#{digest}"
    unless entry["push"]
      verified = system("cosign", "verify", "--certificate-identity-regexp", identity,
                        "--certificate-oidc-issuer", "https://token.actions.githubusercontent.com",
                        ref, out: File::NULL, err: File::NULL)
      if verified
        puts "signed already #{tag}"
        next
      end
    end
    puts "#{dry_run ? "would sign" : "signing"} #{tag}"
    run("cosign", "sign", "--yes", ref) unless dry_run
  end
end

USAGE = "usage: publish_images.rb plan|push <dir> <repo> <plan.json> | sign <repo> <plan.json> [--dry-run]"

cmd, *args = ARGV
dry_run = args.include?("--dry-run")
args -= ["--dry-run"]
case [cmd, args.size]
when ["plan", 3] then plan(*args)
when ["push", 3] then push(*args)
when ["sign", 2] then sign(*args, dry_run)
else abort USAGE
end
