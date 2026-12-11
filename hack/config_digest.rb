# Hash of an image config's content rather than its bytes: tools that
# re-serialise the config JSON on the way to a registry change its blob
# digest while the image stays the same. Sorting keys before hashing makes
# the local copy and the registry copy agree either way.

require "digest"
require "json"

module ConfigDigest
  def self.of(json) = Digest::SHA256.hexdigest(JSON.generate(canonical(JSON.parse(json))))

  def self.canonical(value)
    case value
    when Hash then value.sort.to_h.transform_values { |v| canonical(v) }
    when Array then value.map { |v| canonical(v) }
    else value
    end
  end
end
