/**************************************************************************/
/*  test_portable_compressed_texture.cpp                                    */
/**************************************************************************/
/*                         This file is part of:                          */
/*                             GODOT ENGINE                               */
/*                        https://godotengine.org                         */
/**************************************************************************/
/* Copyright (c) 2014-present Godot Engine contributors (see AUTHORS.md). */
/* Copyright (c) 2007-2014 Juan Linietsky, Ariel Manzur.                  */
/*                                                                        */
/* Permission is hereby granted, free of charge, to any person obtaining  */
/* a copy of this software and associated documentation files (the        */
/* "Software"), to deal in the Software without restriction, including    */
/* without limitation the rights to use, copy, modify, merge, publish,    */
/* distribute, sublicense, and/or sell copies of the Software, and to     */
/* permit persons to whom the Software is furnished to do so, subject to  */
/* the following conditions:                                              */
/*                                                                        */
/* The above copyright notice and this permission notice shall be         */
/* included in all copies or substantial portions of the Software.        */
/*                                                                        */
/* THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,        */
/* EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF     */
/* MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. */
/* IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY   */
/* CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,   */
/* TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE      */
/* SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.                 */
/**************************************************************************/

#include "tests/test_macros.h"

TEST_FORCE_LINK(test_portable_compressed_texture)

#include "core/io/dir_access.h"
#include "core/io/file_access.h"
#include "core/io/image.h"
#include "core/io/resource_format_binary.h"
#include "core/io/resource_loader.h"
#include "core/io/resource_saver.h"
#include "scene/resources/portable_compressed_texture.h"
#include "tests/test_utils.h"

namespace TestPortableCompressedTexture {

using CompressionMode = PortableCompressedTexture2D::CompressionMode;

// Every byte differs from its neighbors, so data read at a wrong offset can't pass for the right data.
static Ref<Image> _create_image(int p_width, int p_height, Image::Format p_format) {
	Vector<uint8_t> data;
	data.resize(Image::get_image_data_size(p_width, p_height, p_format, true));
	uint8_t *w = data.ptrw();
	uint32_t state = 12345;
	for (int64_t i = 0; i < data.size(); i++) {
		state = state * 1664525u + 1013904223u;
		w[i] = state >> 24;
	}
	return Image::create_from_data(p_width, p_height, true, p_format, data);
}

static Ref<PortableCompressedTexture2D> _create_texture(const Ref<Image> &p_image, CompressionMode p_mode) {
	Ref<PortableCompressedTexture2D> texture;
	texture.instantiate();
	texture->set_keep_compressed_buffer(true); // Or there is nothing to save.
	texture->create_from_image(p_image, p_mode);
	return texture;
}

// Saves the texture inside of another resource, and reads it back like the renderer does for texture streaming.
static void _test_mips(const Ref<Image> &p_image, CompressionMode p_mode, uint32_t p_flags) {
	Ref<Resource> container;
	container.instantiate();
	container->set_name("Container");
	container->set_meta("other", _create_texture(_create_image(16, 16, Image::FORMAT_RGBA8), PortableCompressedTexture2D::COMPRESSION_MODE_LOSSLESS));
	container->set_meta("texture", _create_texture(p_image, p_mode));

	const String path = TestUtils::get_temp_path("embedded_texture.res");
	REQUIRE(ResourceSaver::save(container, path, p_flags) == OK);

	const Ref<Resource> loaded = ResourceLoader::load(path, "", ResourceFormatLoader::CACHE_MODE_IGNORE);
	REQUIRE(loaded.is_valid());
	const Ref<PortableCompressedTexture2D> texture = loaded->get_meta("texture");
	REQUIRE(texture.is_valid());
	const String texture_path = path + "::" + texture->get_path().get_slice("::", 1);

	const Vector<Ref<Image>> full = PortableCompressedTexture2D::load_mips_from_path(texture_path, 0, 1, 0);
	REQUIRE(full.size() == 1);
	CHECK(full[0]->get_size() == p_image->get_size());
	CHECK(full[0]->get_mipmap_count() == p_image->get_mipmap_count());
	if (p_mode != PortableCompressedTexture2D::COMPRESSION_MODE_BASIS_UNIVERSAL) {
		CHECK(full[0]->get_data() == p_image->get_data());
	}

	for (int skip_mips = 1; skip_mips <= p_image->get_mipmap_count(); skip_mips++) {
		const Vector<Ref<Image>> images = PortableCompressedTexture2D::load_mips_from_path(texture_path, 0, 1, skip_mips);
		REQUIRE(images.size() == 1);
		CHECK(images[0]->get_width() == MAX(p_image->get_width() >> skip_mips, 1));
		CHECK(images[0]->get_height() == MAX(p_image->get_height() >> skip_mips, 1));
		CHECK(images[0]->get_format() == full[0]->get_format());
		CHECK(images[0]->get_data() == full[0]->get_data().slice(full[0]->get_mipmap_offset(skip_mips)));
	}

	DirAccess::remove_absolute(path);
}

TEST_CASE("[SceneTree][PortableCompressedTexture2D] Any mip can be the first one loaded from a resource file") {
	for (const uint32_t flags : { uint32_t(ResourceSaver::FLAG_NONE), uint32_t(ResourceSaver::FLAG_COMPRESS) }) {
		CAPTURE(flags);
		SUBCASE("Block compressed") {
			_test_mips(_create_image(256, 64, Image::FORMAT_BPTC_RGBA), PortableCompressedTexture2D::COMPRESSION_MODE_BPTC, flags);
		}
		SUBCASE("Lossless") {
			_test_mips(_create_image(64, 32, Image::FORMAT_RGBA8), PortableCompressedTexture2D::COMPRESSION_MODE_LOSSLESS, flags);
		}
		if (Image::basis_universal_packer && Image::basis_universal_unpacker_ptr) {
			SUBCASE("Basis Universal") {
				_test_mips(_create_image(128, 64, Image::FORMAT_RGBA8), PortableCompressedTexture2D::COMPRESSION_MODE_BASIS_UNIVERSAL, flags);
			}
		}
	}
}

TEST_CASE("[SceneTree][PortableCompressedTexture2D] A renderer without streaming loads the whole texture") {
	const Ref<Image> image = _create_image(256, 128, Image::FORMAT_BPTC_RGBA);
	const Ref<PortableCompressedTexture2D> texture = _create_texture(image, PortableCompressedTexture2D::COMPRESSION_MODE_BPTC);
	CHECK(texture->get_size() == Size2(256, 128));
	CHECK(texture->get_format() == Image::FORMAT_BPTC_RGBA);
	REQUIRE(texture->get_image().is_valid());
	CHECK(texture->get_image()->get_data() == image->get_data());
}

TEST_CASE("[ResourceFormatLoaderBinary] Bytes of an internal resource that isn't there") {
	Ref<Resource> resource;
	resource.instantiate();
	const String path = TestUtils::get_temp_path("no_internal_resource.res");
	REQUIRE(ResourceSaver::save(resource, path) == OK);
	CHECK(ResourceFormatLoaderBinary::load_internal_resource_bytes(path, "missing", "_data").is_empty());
	DirAccess::remove_absolute(path);
}

} // namespace TestPortableCompressedTexture
