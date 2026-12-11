# Reading and assembling OCI image layouts: the directory format the built
# images are saved in (build_images.rb) and pushed from (publish_images.rb).
# Images in a layout are told apart by their ref name annotation.

require "digest"
require "fileutils"
require "json"

module OciLayout
  REF_NAME = "org.opencontainers.image.ref.name"
  INDEX_TYPE = "application/vnd.oci.image.index.v1+json"

  def self.blob_path(layout, digest) = File.join(layout, "blobs", *digest.split(":", 2))

  # The manifest descriptor index.json holds under a ref name.
  def self.descriptor(layout, name)
    index = JSON.parse(File.read(File.join(layout, "index.json")))
    index.fetch("manifests").find { |m| m.dig("annotations", REF_NAME) == name } or
      abort "oci_layout: no image #{name} in #{layout}"
  end

  def self.manifest(layout, name) = JSON.parse(File.read(blob_path(layout, descriptor(layout, name).fetch("digest"))))

  def self.config(layout, name) = File.read(blob_path(layout, manifest(layout, name).fetch("config").fetch("digest")))

  # A new layout at dest holding one image index, under ref name `name`, over
  # the image of that name in each of `layouts` ({platform => layout}).
  # Blobs are hard-linked where the filesystem allows. Returns the index digest.
  def self.merge(layouts, name, dest)
    FileUtils.rm_rf(dest)
    FileUtils.mkdir_p(File.join(dest, "blobs", "sha256"))
    manifests = layouts.map do |platform, layout|
      desc = descriptor(layout, name)
      image = manifest(layout, name)
      [desc, image.fetch("config"), *image.fetch("layers")].each { |d| link_blob(layout, dest, d.fetch("digest")) }
      desc.slice("mediaType", "digest", "size").merge("platform" => platform)
    end
    index = JSON.generate({"schemaVersion" => 2, "mediaType" => INDEX_TYPE, "manifests" => manifests})
    digest = "sha256:#{Digest::SHA256.hexdigest(index)}"
    File.write(blob_path(dest, digest), index)
    File.write(File.join(dest, "oci-layout"), JSON.generate({"imageLayoutVersion" => "1.0.0"}))
    File.write(File.join(dest, "index.json"), JSON.generate({
      "schemaVersion" => 2,
      "manifests" => [{"mediaType" => INDEX_TYPE, "digest" => digest, "size" => index.bytesize,
                       "annotations" => {REF_NAME => name}}],
    }))
    digest
  end

  def self.link_blob(from, to, digest)
    src, dst = blob_path(from, digest), blob_path(to, digest)
    return if File.exist?(dst)
    File.link(src, dst)
  rescue SystemCallError
    FileUtils.cp(src, dst)
  end
end
