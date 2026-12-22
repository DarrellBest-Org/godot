/**************************************************************************/
/*  test_compressed_texture.cpp                                             */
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

TEST_FORCE_LINK(test_compressed_texture)

#include "core/io/dir_access.h"
#include "core/io/file_access.h"
#include "core/io/image.h"
#include "scene/resources/compressed_texture.h"
#include "tests/test_utils.h"

namespace TestCompressedTexture {

using DataFormat = CompressedTexture2D::DataFormat;

// Every byte differs from its neighbors, so data read at a wrong offset can't pass for the right data.
static Ref<Image> _create_image(int p_width, int p_height, Image::Format p_format, bool p_mipmaps, uint32_t p_seed = 0) {
	Vector<uint8_t> data;
	data.resize(Image::get_image_data_size(p_width, p_height, p_format, p_mipmaps));
	uint8_t *w = data.ptrw();
	uint32_t state = 12345 + p_seed;
	for (int64_t i = 0; i < data.size(); i++) {
		state = state * 1664525u + 1013904223u;
		w[i] = state >> 24;
	}
	return Image::create_from_data(p_width, p_height, p_mipmaps, p_format, data);
}

// Same layout as ResourceImporterTexture writes.
static void _save_ctex(const String &p_path, const Ref<Image> &p_image, DataFormat p_data_format) {
	Ref<FileAccess> f = FileAccess::open(p_path, FileAccess::WRITE);
	REQUIRE(f.is_valid());
	f->store_buffer((const uint8_t *)"GST2", 4);
	f->store_32(CompressedTexture2D::FORMAT_VERSION);
	f->store_32(p_image->get_width());
	f->store_32(p_image->get_height());
	f->store_32(p_image->has_mipmaps() ? CompressedTexture2D::FORMAT_BIT_HAS_MIPMAPS : 0);
	f->store_32(uint32_t(-1)); // Mipmap limit.
	f->store_32(0);
	f->store_32(0);
	f->store_32(0);

	f->store_32(p_data_format);
	f->store_16(p_image->get_width());
	f->store_16(p_image->get_height());
	f->store_32(p_image->get_mipmap_count());
	f->store_32(p_image->get_format());
	if (p_data_format == CompressedTexture2D::DATA_FORMAT_IMAGE) {
		f->store_buffer(p_image->get_data());
		return;
	}
	for (int i = 0; i <= p_image->get_mipmap_count(); i++) {
		const Ref<Image> mip = i ? p_image->get_image_from_mipmap(i) : p_image;
		const Vector<uint8_t> packed = p_data_format == CompressedTexture2D::DATA_FORMAT_PNG ? Image::png_packer(mip) : Image::webp_lossless_packer(mip);
		f->store_32(packed.size());
		f->store_buffer(packed);
	}
}

static Ref<Image> _load(const String &p_path, int p_skip_mips) {
	const Vector<Ref<Image>> images = CompressedTexture2D::load_mips_from_path(p_path, 0, 1, p_skip_mips);
	return images.is_empty() ? Ref<Image>() : images[0];
}

static void _check_every_skip_level(const Ref<Image> &p_image, DataFormat p_data_format) {
	const String path = TestUtils::get_temp_path("streamed_mips.ctex");
	_save_ctex(path, p_image, p_data_format);

	const Ref<Image> full = _load(path, 0);
	REQUIRE(full.is_valid());
	const Vector<uint8_t> full_data = full->get_data();
	CHECK(full->get_format() == p_image->get_format());
	CHECK(full->get_mipmap_count() == p_image->get_mipmap_count());
	CHECK(full_data == p_image->get_data());

	const int mipmaps = p_image->get_mipmap_count();
	for (int skip = 1; skip <= mipmaps; skip++) {
		CAPTURE(skip);
		const Ref<Image> tail = _load(path, skip);
		REQUIRE(tail.is_valid());
		CHECK(tail->get_width() == MAX(p_image->get_width() >> skip, 1));
		CHECK(tail->get_height() == MAX(p_image->get_height() >> skip, 1));
		CHECK(tail->get_mipmap_count() == mipmaps - skip);
		CHECK(tail->get_format() == p_image->get_format());
		CHECK(tail->get_data() == full_data.slice(p_image->get_mipmap_offset(skip)));
	}

	// Asking for too much gives the smallest mip.
	const Ref<Image> smallest = _load(path, mipmaps + 5);
	REQUIRE(smallest.is_valid());
	CHECK(smallest->get_size() == Size2i(1, 1));

	DirAccess::remove_absolute(path);
}

TEST_CASE("[CompressedTexture2D] Any mip can be the first one loaded, uncompressed") {
	_check_every_skip_level(_create_image(64, 64, Image::FORMAT_RGBA8, true), CompressedTexture2D::DATA_FORMAT_IMAGE);
	_check_every_skip_level(_create_image(128, 16, Image::FORMAT_RGB8, true), CompressedTexture2D::DATA_FORMAT_IMAGE);
	_check_every_skip_level(_create_image(7, 45, Image::FORMAT_RG8, true), CompressedTexture2D::DATA_FORMAT_IMAGE);
	_check_every_skip_level(_create_image(32, 32, Image::FORMAT_RGBAH, true), CompressedTexture2D::DATA_FORMAT_IMAGE);
}

TEST_CASE("[CompressedTexture2D] Any mip can be the first one loaded, block compressed") {
	_check_every_skip_level(_create_image(64, 64, Image::FORMAT_DXT1, true), CompressedTexture2D::DATA_FORMAT_IMAGE);
	_check_every_skip_level(_create_image(16, 128, Image::FORMAT_BPTC_RGBA, true), CompressedTexture2D::DATA_FORMAT_IMAGE);
	_check_every_skip_level(_create_image(100, 60, Image::FORMAT_DXT5, true), CompressedTexture2D::DATA_FORMAT_IMAGE);
}

TEST_CASE("[CompressedTexture2D] Any mip can be the first one loaded, PNG and WebP") {
	if (Image::png_packer && Image::png_unpacker) {
		_check_every_skip_level(_create_image(64, 32, Image::FORMAT_RGB8, true), CompressedTexture2D::DATA_FORMAT_PNG);
	}
	if (Image::webp_lossless_packer && Image::webp_unpacker) {
		_check_every_skip_level(_create_image(32, 64, Image::FORMAT_RGB8, true), CompressedTexture2D::DATA_FORMAT_WEBP);
	}
}

static void _check_every_layer(const Vector<Ref<Image>> &p_layers, DataFormat p_data_format) {
	const String layer_path = TestUtils::get_temp_path("layer.ctex");
	const String path = TestUtils::get_temp_path("streamed_layers.ctexarray");
	{
		// Same layout as ResourceImporterLayeredTexture writes.
		Ref<FileAccess> f = FileAccess::open(path, FileAccess::WRITE);
		REQUIRE(f.is_valid());
		f->store_buffer((const uint8_t *)"GSTL", 4);
		f->store_32(CompressedTextureLayered::FORMAT_VERSION);
		f->store_32(p_layers.size());
		f->store_32(TextureLayered::LAYERED_TYPE_2D_ARRAY);
		f->store_32(0);
		f->store_32(uint32_t(-1)); // Mipmap limit.
		f->store_32(0);
		f->store_32(0);
		f->store_32(0);
		for (const Ref<Image> &layer : p_layers) {
			_save_ctex(layer_path, layer, p_data_format);
			f->store_buffer(FileAccess::get_file_as_bytes(layer_path).slice(36)); // Without the header of the file.
		}
	}

	for (int skip = 0; skip <= p_layers[0]->get_mipmap_count(); skip++) {
		CAPTURE(skip);
		const Vector<Ref<Image>> all = CompressedTextureLayered::load_mips_from_path(path, 0, p_layers.size(), skip);
		REQUIRE(all.size() == p_layers.size());
		for (int i = 0; i < p_layers.size(); i++) {
			CAPTURE(i);
			const Vector<uint8_t> expected = p_layers[i]->get_data().slice(p_layers[i]->get_mipmap_offset(skip));
			CHECK(all[i]->get_width() == MAX(p_layers[i]->get_width() >> skip, 1));
			CHECK(all[i]->get_data() == expected);
			const Vector<Ref<Image>> one = CompressedTextureLayered::load_mips_from_path(path, i, 1, skip);
			REQUIRE(one.size() == 1);
			CHECK(one[0]->get_data() == expected);
		}
	}

	ERR_PRINT_OFF;
	CHECK(CompressedTextureLayered::load_mips_from_path(path, 1, p_layers.size(), 0).is_empty());
	ERR_PRINT_ON;

	DirAccess::remove_absolute(layer_path);
	DirAccess::remove_absolute(path);
}

TEST_CASE("[CompressedTextureLayered] Any layer can be loaded from any mip on") {
	for (const Image::Format format : { Image::FORMAT_RGB8, Image::FORMAT_DXT1, Image::FORMAT_BPTC_RGBA }) {
		CAPTURE(format);
		Vector<Ref<Image>> layers;
		for (int i = 0; i < 3; i++) {
			layers.push_back(_create_image(64, 32, format, true, i));
		}
		CHECK(layers[0]->get_data() != layers[1]->get_data());
		_check_every_layer(layers, CompressedTexture2D::DATA_FORMAT_IMAGE);
		if (format == Image::FORMAT_RGB8 && Image::png_packer && Image::png_unpacker) {
			_check_every_layer(layers, CompressedTexture2D::DATA_FORMAT_PNG);
		}
	}
}

using Page = RenderingServerTypes::TextureStreamingPage;

TEST_CASE("[CompressedTexture2D] Single pages have the pixels of the image, with a border that wraps around") {
	const int width = 512;
	const int height = 256;
	Ref<Image> image = Image::create_empty(width, height, false, Image::FORMAT_RGBA8);
	for (int y = 0; y < height; y++) {
		for (int x = 0; x < width; x++) {
			image->set_pixel(x, y, Color::from_rgba8(x & 0xFF, y & 0xFF, (x * 7 + y * 13) & 0xFF, x >> 8));
		}
	}
	image->generate_mipmaps();
	const String path = TestUtils::get_temp_path("pages.ctex");
	_save_ctex(path, image, CompressedTexture2D::DATA_FORMAT_IMAGE);

	const int page_size = 128;
	const int border = 8;
	const int size = page_size + 2 * border;
	const Vector<Page> pages = { { 0, 0, 0 }, { 0, 3, 1 }, { 0, 2, 0 }, { 1, 1, 0 }, { 2, 0, 0 }, { 6, 0, 0 } };
	const Vector<Vector<uint8_t>> data = CompressedTexture2D::load_pages_from_path(path, pages, page_size, border);
	REQUIRE(data.size() == pages.size());
	for (int i = 0; i < pages.size(); i++) {
		CAPTURE(i);
		REQUIRE(data[i].size() == size * size * 4);
		const Ref<Image> page = Image::create_from_data(size, size, false, Image::FORMAT_RGBA8, data[i]);
		const Ref<Image> mip = pages[i].mip ? image->get_image_from_mipmap(pages[i].mip) : image;
		int wrong = 0;
		for (int y = 0; y < size; y++) {
			for (int x = 0; x < size; x++) {
				const int from_x = Math::posmod(pages[i].x * page_size - border + x, mip->get_width());
				const int from_y = Math::posmod(pages[i].y * page_size - border + y, mip->get_height());
				wrong += page->get_pixel(x, y) != mip->get_pixel(from_x, from_y);
			}
		}
		CHECK(wrong == 0);
	}
}

TEST_CASE("[CompressedTexture2D] Single pages of block compressed images") {
	const int side = 256;
	Vector<uint8_t> blocks;
	blocks.resize(Image::get_image_data_size(side, side, Image::FORMAT_DXT1, true));
	uint64_t *ids = reinterpret_cast<uint64_t *>(blocks.ptrw());
	for (int64_t i = 0; i < blocks.size() / 8; i++) {
		ids[i] = i;
	}
	const String path = TestUtils::get_temp_path("pages_dxt1.ctex");
	_save_ctex(path, Image::create_from_data(side, side, true, Image::FORMAT_DXT1, blocks), CompressedTexture2D::DATA_FORMAT_IMAGE);

	// 2 blocks of border on each side of 32.
	const Vector<Vector<uint8_t>> data = CompressedTexture2D::load_pages_from_path(path, { { 0, 1, 0 }, { 6, 0, 0 } }, 128, 8);
	REQUIRE(data.size() == 2);
	REQUIRE(data[0].size() == 36 * 36 * 8);
	const uint64_t *page = reinterpret_cast<const uint64_t *>(data[0].ptr());
	CHECK(page[0] == 62 * 64 + 30); // From the opposite side.
	CHECK(page[2 * 36 + 2] == 32);
	CHECK(page[2 * 36 + 33] == 63);
	CHECK(page[2 * 36 + 34] == 0);
	CHECK(page[35 * 36 + 35] == 33 * 64 + 1);

	// The mip with 4x4 pixels is one block, which repeats.
	const uint64_t smallest = Image::get_image_mipmap_offset(side, side, Image::FORMAT_DXT1, 6) / 8;
	const uint64_t *small_page = reinterpret_cast<const uint64_t *>(data[1].ptr());
	CHECK(small_page[0] == smallest);
	CHECK(small_page[36 * 36 - 1] == smallest);
}

TEST_CASE("[CompressedTexture2D] Single pages can't be read from every file") {
	const String path = TestUtils::get_temp_path("no_pages.ctex");
	Ref<Image> image = Image::create_empty(256, 256, true, Image::FORMAT_RGBA8);
	ERR_PRINT_OFF;
	_save_ctex(path, image, CompressedTexture2D::DATA_FORMAT_PNG);
	CHECK(CompressedTexture2D::load_pages_from_path(path, { { 0, 0, 0 } }, 128, 8).is_empty());
	_save_ctex(path, Image::create_empty(300, 256, true, Image::FORMAT_RGBA8), CompressedTexture2D::DATA_FORMAT_IMAGE);
	CHECK(CompressedTexture2D::load_pages_from_path(path, { { 0, 0, 0 } }, 128, 8).is_empty());
	_save_ctex(path, image, CompressedTexture2D::DATA_FORMAT_IMAGE);
	CHECK(CompressedTexture2D::load_pages_from_path(path, { { 9, 0, 0 } }, 128, 8).is_empty());
	CHECK(CompressedTexture2D::load_pages_from_path(path + ".missing", { { 0, 0, 0 } }, 128, 8).is_empty());
	ERR_PRINT_ON;
}

TEST_CASE("[CompressedTexture2D] Mips left out by texture streaming") {
	CompressedTexture2D::ImageHeader header;
	header.width = 4096;
	header.height = 1024;
	header.mipmaps = 12;
	header.format = Image::FORMAT_DXT1;
	CHECK(CompressedTexture2D::get_streaming_tail_mip(header, 128) == 5);
	CHECK(CompressedTexture2D::get_streaming_tail_mip(header, 4096) == 0);

	SUBCASE("Without mipmaps there is nothing to leave out") {
		header.mipmaps = 0;
		CHECK(CompressedTexture2D::get_streaming_tail_mip(header, 128) == 0);
	}

	SUBCASE("A mip count that doesn't match the size") {
		header.mipmaps = 200;
		CHECK(CompressedTexture2D::get_streaming_tail_mip(header, 128) == 0);
	}

	SUBCASE("Basis Universal can't be read partially") {
		header.data_format = CompressedTexture2D::DATA_FORMAT_BASIS_UNIVERSAL;
		CHECK(CompressedTexture2D::get_streaming_tail_mip(header, 128) == 0);
	}

	SUBCASE("Compressed mips must start on whole blocks") {
		header.width = 1000;
		header.height = 1000;
		header.mipmaps = 9;
		CHECK(CompressedTexture2D::get_streaming_tail_mip(header, 128) == 1); // 500, as 250 is not a multiple of 4.
		header.format = Image::FORMAT_RGBA8;
		CHECK(CompressedTexture2D::get_streaming_tail_mip(header, 128) == 3);
	}
}

TEST_CASE("[SceneTree][CompressedTexture2D] A renderer without streaming loads the whole texture") {
	const Ref<Image> image = _create_image(256, 128, Image::FORMAT_RGBA8, true);
	const String path = TestUtils::get_temp_path("not_streamed.ctex");
	_save_ctex(path, image, CompressedTexture2D::DATA_FORMAT_IMAGE);

	Ref<CompressedTexture2D> texture;
	texture.instantiate();
	CHECK(texture->load(path) == OK);
	CHECK(texture->get_size() == Size2(256, 128));
	CHECK(texture->get_format() == Image::FORMAT_RGBA8);
	REQUIRE(texture->get_image().is_valid());
	CHECK(texture->get_image()->get_data() == image->get_data());

	DirAccess::remove_absolute(path);
}

} // namespace TestCompressedTexture
