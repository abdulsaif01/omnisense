import 'dart:typed_data';

abstract class EmbeddingService {
  Future<void> initialize();
  Future<List<double>> generateEmbedding(Uint8List imageBytes);
  double calculateCosineSimilarity(List<double> vecA, List<double> vecB);
}
